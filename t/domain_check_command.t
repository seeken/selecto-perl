use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use File::Temp qw(tempdir);
use Selecto::Domain ();

# bin/selecto-domain check validates Domain v3 files offline without opening any
# database and without mutating input files.

my $json = Cpanel::JSON::XS->new->utf8->canonical;
sub slurp { open my $in, '<:raw', $_[0] or die "$_[0]: $!"; local $/; return scalar <$in> }

my $valid_doc = {
    schema_version => 3,
    name           => 'orders',
    source         => {
        source_table => 'orders',
        primary_key  => 'id',
        rows         => { tenant => 'tenant_id' },
        columns      => {
            id        => { type => 'integer' },
            tenant_id => { type => 'integer' },
        },
    },
};

my $shared_to_tenant_doc = {
    schema_version => 3,
    name           => 'bad_catalog',
    source         => {
        source_table => 'products',
        primary_key  => 'id',
        rows         => 'shared',
        columns      => { id => { type => 'integer' } },
        associations => {
            orders => {
                to          => 'orders',
                on          => { id => 'product_id' },
                cardinality => 'many',
                join        => 'left',
            },
        },
    },
    schemas => {
        orders => {
            source_table => 'orders',
            primary_key  => 'id',
            rows         => { tenant => 'tenant_id' },
            columns      => {
                id         => { type => 'integer' },
                tenant_id  => { type => 'integer' },
                product_id => { type => 'integer' },
            },
        },
    },
};

my $warning_doc = {
    schema_version => 3,
    name           => 'with_hidden_disagree',
    source         => {
        source_table => 'items',
        primary_key  => 'id',
        rows         => 'shared',
        columns      => {
            id     => { type => 'integer' },
            secret => { type => 'string', hidden => JSON::PP::true },
        },
    },
    schemas => {
        items_open => {
            source_table => 'items',
            primary_key  => 'id',
            rows         => 'shared',
            columns      => {
                id     => { type => 'integer' },
                secret => { type => 'string' },
            },
        },
    },
};

my $dir = tempdir( CLEANUP => 1 );
mkdir "$dir/$_" or die $! for qw(none domains);

# Any use of a database would end the command.
for my $module (qw(DBI DBD::Pg DBD::SQLite)) {
    my $path = $module =~ s{::}{/}gr;
    if ( $path =~ m{(.*)/} ) { mkdir "$dir/none/$1" }
    open my $out, '>', "$dir/none/$path.pm" or die $!;
    print $out "die 'the command used a database';\n";
    close $out;
}

my %docs = (
    '001_valid.json'   => $valid_doc,
    '002_refused.json' => $shared_to_tenant_doc,
    '003_warning.json' => $warning_doc,
);
my @files;
for my $name ( sort keys %docs ) {
    my $f = "$dir/domains/$name";
    push @files, $f;
    open my $out, '>:raw', $f or die $!;
    print $out $json->encode( $docs{$name} );
    close $out;
    utime 1, 1, $f;
}
my %before = map { ( $_ => slurp($_) ) } @files;
chmod 0555, "$dir/domains";

sub run_check {
    open my $in, '-|', $^X, "-I$dir/none", '-Ilib', 'bin/selecto-domain', 'check', @_ or die $!;
    local $/;
    my $said = <$in>;
    close $in;
    return ( $said, $? >> 8 );
}

my ( $said, $status ) = run_check( '--format', 'json', @files );
is $status, 1, 'the status says that a domain is refused';
my $results = $json->decode($said);
is @$results, 3, 'one result for each file';
ok $results->[0]{valid}, 'valid v3 domain passes';
ok !$results->[1]{valid}, 'shared-to-tenant v3 domain is refused';
ok scalar( @{ $results->[1]{errors} } ) >= 1, 'refused domain has structured errors';
ok $results->[2]{valid}, 'warning domain is still valid';
ok scalar( @{ $results->[2]{warnings} } ) >= 1, 'warning domain reports warnings';

( $said, $status ) = run_check(@files);
is $status, 1, 'the text form has the same status';
is scalar( () = $said =~ /^\S+\.json: (?:valid|invalid)$/mg ), 3, 'and names each file';
is_deeply { map { ( $_ => slurp($_) ) } @files }, \%before, 'the files are as before';
is scalar( grep { ( stat $_ )[9] == 1 } @files ), scalar(@files), 'and were not written';
is_deeply [ sort glob "$dir/domains/*" ], \@files, 'there is no new file';
chmod 0755, "$dir/domains";

( $said, $status ) = run_check( $files[0] );
is $status, 0, 'single valid file exits 0';
( $said, $status ) = run_check( $files[2] );
is $status, 0, 'warning file exits 0 without --strict';
( $said, $status ) = run_check( '--strict', $files[2] );
is $status, 1, 'warning file exits 1 with --strict';

# Exported as_document from Perl parses and checks cleanly via CLI
my $domain   = Selecto::Domain->parse($valid_doc);
my $exported = "$dir/perl.json";
open my $out, '>:raw', $exported or die $!;
print $out Cpanel::JSON::XS->new->utf8->canonical->convert_blessed->encode( $domain->as_document );
close $out;
( $said, $status ) = run_check($exported);
is $status, 0, 'exported v3 document passes CLI check' or diag $said;

done_testing;
