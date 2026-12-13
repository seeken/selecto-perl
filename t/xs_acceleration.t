use 5.034;
use strict;
use warnings;
use utf8;

use Test::More;
use JSON::PP ();
use Tie::Hash ();
use Selecto::Analytics::Pipeline ();
use Selecto::API::ResponsePolicy ();
use Selecto::API::ResultFormatter ();
use Selecto::Limits ();
use Selecto::OperationBudget ();
use Selecto::XS ();

my $currency = { kind => 'currency', code => 'USD' };

ok( Selecto::XS->available || $ENV{SELECTO_PERL_NO_XS} || $ENV{SELECTO_PUREPERL},
    'Selecto::XS loads when compiled and not disabled' );

# Test apply_series and apply_column across all 9 transforms + gap/cancellation edge cases
{
    my @values = ( 10, undef, 30, 60, 0, -20, '15.5', '.5', '1.' );
    my @rows = map { [ $_, $values[$_] ] } 0 .. $#values;
    my @cases = (
        [ ['percent_of_total'], $currency, 'flow' ],
        [ ['percent_change'], $currency, 'flow' ],
        [ ['percentage_point_change'], { kind => 'percentage', scale => 'whole' }, undef ],
        [ ['index_to_first'], $currency, 'flow' ],
        [ ['cumulative'], $currency, 'flow' ],
        [ [ { type => 'moving_average', parameters => { window => 3 } } ], $currency, 'flow' ],
        [ [ { type => 'exponential_moving_average', parameters => { alpha => 0.4 } } ], $currency, 'flow' ],
        [ ['min_max'], $currency, 'flow' ],
        [ ['z_score'], $currency, 'flow' ],
        [
            [
                { type => 'moving_average', parameters => { window => 3 } },
                'percent_change',
            ],
            $currency,
            'flow'
        ],
    );

    for my $case (@cases) {
        my ( $transforms, $unit, $behavior ) = @$case;
        my $full   = Selecto::Analytics::Pipeline->apply( \@values, $transforms, $unit, $behavior );
        my $series = Selecto::Analytics::Pipeline->apply_series( \@values, $transforms, $unit, $behavior );
        my $col    = Selecto::Analytics::Pipeline->apply_column( \@rows, 1, $transforms, $unit, $behavior );

        is_deeply $series->{unit}, $full->{unit}, 'apply_series preserves unit';
        is_deeply $series->{raw_values}, [ map { $_->{raw_value} } @{ $full->{points} } ],
          'apply_series preserves raw values';
        is_deeply $series->{values}, [ map { $_->{value} } @{ $full->{points} } ],
          'apply_series matches apply values';
        is_deeply $col->{values}, $series->{values}, 'apply_column matches apply_series';
    }

    # Van Herk cancellation stability check (10^16 as 64-bit int exceeds 53-bit float precision)
    my @spike = ( 10_000_000_000_000_000, (1.0) x 19 );
    my $ma = Selecto::Analytics::Pipeline->apply_series(
        \@spike,
        [ { type => 'moving_average', parameters => { window => 5 } } ],
        $currency,
        'flow',
    );
    for my $i ( 5 .. $#spike ) {
        is $ma->{values}[$i], 1.0, "no moving_average cancellation at index $i";
    }
}

# Test CSV/TSV XS fast path parity with Unicode White_Space, Latin-1, UTF-8, negative IVs, limits
{
    my $latin1 = "caf\xe9";
    utf8::downgrade($latin1);
    my $latin1_nbsp = "\xa0=1+1";
    utf8::downgrade($latin1_nbsp);

    my $result = {
        columns => [ 'id', 'utf8', 'latin1', 'nbsp', 'bom', 'neg', 'quote', 'empty' ],
        rows    => [
            [ 1, "Renée\t東京", $latin1, $latin1_nbsp, "\x{feff}=x", -42, 'say "hi", now', undef ],
            [ 2, "\x{3000}+1", "plain", "  -5", "\x{200b}=x", 0, "a\nb", '' ],
        ],
    };

    my $csv = Selecto::API::ResultFormatter->encode_result( 'csv', $result );
    my $tsv = Selecto::API::ResultFormatter->encode_result( 'tsv', $result );

    if ( Selecto::XS->available ) {
        my $limits = Selecto::Limits->new;
        my $xs_csv = Selecto::XS::encode_delimited_fast(
            $result, ',',
            $limits->get('max_response_nodes'),
            $limits->get('max_response_depth'),
            $limits->get('max_response_bytes'),
        );
        my $xs_tsv = Selecto::XS::encode_delimited_fast(
            $result, "\t",
            $limits->get('max_response_nodes'),
            $limits->get('max_response_depth'),
            $limits->get('max_response_bytes'),
        );
        is $xs_csv, $csv, 'XS CSV matches ResultFormatter byte-for-byte';
        is $xs_tsv, $tsv, 'XS TSV matches ResultFormatter byte-for-byte';

        # Exceeding max_response_bytes must fall back and throw api_result_limit_exceeded
        my $tight = Selecto::Limits->new( max_response_bytes => 10 );
        my $err = eval {
            Selecto::API::ResultFormatter->encode_result( 'csv', $result, limits => $tight );
            undef;
        } // $@;
        is $err->code, 'api_result_limit_exceeded', 'XS fast path enforces max_response_bytes via fallback';
    }
}

# Test check_json_within, check_tree_fast, admit_scalar_rows, normalize_remote_rows
if ( Selecto::XS->available ) {
    my $limits = Selecto::Limits->new;

    # 1. check_json_within
    {
        my $payload = {
            ok   => JSON::PP::true,
            rows => [ [ 1, "Renée\n\"quote\"", undef, JSON::PP::false ] ],
            meta => { count => 1, empty => [] },
        };
        my $xs_bytes = Selecto::XS::check_json_within(
            $payload,
            $limits->get('max_response_nodes'),
            $limits->get('max_response_depth'),
            $limits->get('max_response_bytes'),
        );
        my $expected = length( JSON::PP->new->utf8->canonical->encode($payload) );
        is $xs_bytes, $expected, 'check_json_within computes exact UTF-8 JSON byte length';

        my %cycle;
        $cycle{self} = \%cycle;
        is Selecto::XS::check_json_within( \%cycle, 1000, 64, 10000 ), undef,
          'check_json_within bails out on cycles';

        tie my %tied, 'Tie::StdHash';
        $tied{a} = 'hello';
        is Selecto::XS::check_json_within( \%tied, 1000, 64, 10000 ), undef,
          'check_json_within bails out on tied hashes';
    }

    # 2. check_tree_fast
    {
        my $tree = { a => [ 1, 'two', undef ], b => JSON::PP::true };
        my $res = Selecto::XS::check_tree_fast( $tree, 100, 10, 1000, -1, undef );
        is_deeply $res, [ 6, 1 + 1 + 1 + 3 + 1 ],
          'check_tree_fast matches pure-Perl node and byte accounting';

        tie my %tied, 'Tie::StdHash';
        $tied{k} = 'v';
        is Selecto::XS::check_tree_fast( \%tied, 100, 10, 1000, -1, undef ), undef,
          'check_tree_fast bails out on tied hashes';

        my %cycle;
        $cycle{loop} = \%cycle;
        is Selecto::XS::check_tree_fast( \%cycle, 100, 10, 1000, -1, undef ), undef,
          'check_tree_fast bails out on cycles';
    }

    # 3. admit_scalar_rows
    {
        my $rows = [ [ 1, 'alpha', 0 ], [ 2, undef, 0 ] ];
        ok Selecto::XS::admit_scalar_rows( $rows, 2, 10, 20, 100, 100, 10, 1000 ),
          'admit_scalar_rows admits valid scalar rows';
        is_deeply $rows, [ [ 1, 'alpha' ], [ 2, undef ] ],
          'admit_scalar_rows strips overflow sentinel in pass 2';

        my $overflow = [ [ 1, 'ok', 0 ], [ 2, 'overflow', 1 ] ];
        is Selecto::XS::admit_scalar_rows( $overflow, 2, 10, 20, 100, 100, 10, 1000 ), undef,
          'admit_scalar_rows bails out when overflow sentinel is truthy';
        is_deeply $overflow, [ [ 1, 'ok', 0 ], [ 2, 'overflow', 1 ] ],
          'admit_scalar_rows leaves rows untouched on bailout';
    }

    # 4. normalize_remote_rows
    {
        my $cols = [
            { name => 'id',   type => 'integer', nullable => 0 },
            { name => 'big',  type => 'integer', nullable => 0 },
            { name => 'amt',  type => 'decimal', nullable => 1 },
            { name => 'flag', type => 'boolean', nullable => 0 },
            { name => 'day',  type => 'date',    nullable => 1 },
            { name => 'txt',  type => 'string',  nullable => 1 },
        ];
        my $rows = [
            [ '42', '9007199254740993', '12.34', '1', '2024-02-29', 'hi' ],
            [ 7,    '10',               undef,   '0', undef,        undef ],
        ];
        ok Selecto::XS::normalize_remote_rows( $rows, $cols, JSON::PP::true, JSON::PP::false ),
          'normalize_remote_rows normalizes valid typed rows';
        is $cols->[1]{encoding}, 'decimal-string',
          'normalize_remote_rows promotes >2^53-1 integer column to decimal-string';
        is_deeply $rows, [
            [ 42, '9007199254740993', '12.34', JSON::PP::true,  '2024-02-29', 'hi' ],
            [ 7,  '10',               undef,   JSON::PP::false, undef,        undef ],
        ], 'normalize_remote_rows coerces scalars and booleans in place';

        my $bad_cols = [ { name => 'day', type => 'date', nullable => 0 } ];
        my $bad_rows = [ ['2024-02-29'], ['2025-02-29'] ];
        is Selecto::XS::normalize_remote_rows( $bad_rows, $bad_cols, JSON::PP::true, JSON::PP::false ), undef,
          'normalize_remote_rows rejects invalid non-leap date without mutating';
        is_deeply $bad_rows, [ ['2024-02-29'], ['2025-02-29'] ],
          'normalize_remote_rows leaves rows untouched on bailout';
    }
}

done_testing;
