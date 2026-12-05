use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use JSON::PP         ();
use Encode           qw(encode_utf8);
use File::Temp       qw(tempdir);
use IPC::Open3;
use Symbol qw(gensym);
use Selecto::Domain;
use Selecto::Domain::Check;

my $json = Cpanel::JSON::XS->new->canonical;

sub document {
    return {
        schema_version => 2,
        name           => 'Items',
        source         => {
            source_table => 'items',
            primary_key  => 'id',
            columns      => {
                id   => { type => 'integer', description => 'Identifier' },
                name => { type => 'string',  description => 'Name' }
            },
            associations => {}
        },
        schemas => {},
        joins   => {}
    };
}

sub errors {
    [ map { +{ code => $_->{code}, path => $_->{path} } }
          @{ Selecto::Domain->check( $_[0] )->{errors} } ]
}
for my $flags (
    {
        insertable => JSON::PP::true,
        updatable  => JSON::PP::false,
        immutable  => JSON::PP::true
    },
    { insertable => JSON::PP::false, server_managed => JSON::PP::true },
    { insertable => JSON::PP::true,  updatable      => JSON::PP::true }
  )
{
    my $doc = document();
    $doc->{source}{columns}{name}{redacted} = JSON::PP::false;
    $doc->{writes}{fields}{name} = $flags;
    my $text = $json->encode($doc);
    ok(
        Selecto::Domain->check($text)->{valid},
        'JSON false has native boolean truthiness'
    );
    ok(
        eval { Selecto::Domain->parse($text); 1 },
        'load accepts the same false flags'
    );
}
my $doc = document();
$doc->{extensions}{catalog}{allowed_sources} = [42];
my $before = $json->encode($doc);
is_deeply(
    errors($doc),
    [
        {
            code => 'invalid_catalog',
            path => [ 'extensions', 'catalog', 'allowed_sources' ]
        }
    ],
    'catalog sources require strings'
);
ok(
    !eval { Selecto::Domain->parse($doc); 1 },
    'load refuses numeric catalog source'
);
is( $json->encode($doc), $before,
    'refusal leaves caller number representation unchanged' );
$doc = document();
$doc->{extensions} = {
    catalog => { allowed_sources => ['items'] },
    custom  => { integer         => 42, fraction => 2.5 }
};
$before = $json->encode($doc);
my $fingerprint = Selecto::Domain->check($doc)->{fingerprint};
is( Selecto::Domain->parse($doc)->fingerprint,
    $fingerprint, 'check then first parse preserves identity' );
is( Selecto::Domain->parse($doc)->fingerprint,
    $fingerprint, 'second parse preserves identity' );
is( $json->encode($doc), $before,
    'all caller scalar representations unchanged' );

for my $native ( "caf\xe9", "caf\x{e9}\x{1f600}" ) {
    $doc = document();
    $doc->{name} = $native;
    my $text = $json->encode($doc);
    is( Selecto::Domain->parse($text)->name,
        $native, 'JSON argument is a character string' );
    is(
        Selecto::Domain->check($text)->{fingerprint},
        Selecto::Domain->parse($doc)->fingerprint,
        'character input agrees with hash'
    );
    my $bytes = encode_utf8($text);
    isnt( Selecto::Domain->parse($bytes)->name,
        $native, 'UTF-8 bytes are not decoded by library' );
}
is(
    Selecto::Domain->check('{"a": nesting}')->{errors}[0]{code},
    'invalid_domain',
    'quoted parser context cannot become a depth error'
);
for my $version ( 99, 'bogus', '+01', '1.0', 1.5, JSON::PP::true, '2' ) {
    $doc = document();
    $doc->{schema_version} = $version;
    ok(
        !eval { Selecto::Domain->parse($doc); 1 },
        'unsupported schema version refuses on load'
    );
    ok(
        !Selecto::Domain->check($doc)->{valid},
        'unsupported schema version refuses on check'
    );
}
$doc                   = document();
$doc->{schema_version} = 1;
$doc->{source}{fields} = [ 'id', 'name' ];
my $v1 = Selecto::Domain->check($doc);
ok(
    $v1->{valid}
      && exists( $v1->{fingerprint} )
      && !defined( $v1->{fingerprint} ),
    'valid schema 1 fingerprint is null'
);
is_deeply(
    [ map { $_->{code} } @{ $v1->{warnings} } ],
    ['domain_schema_deprecated'],
    'schema 1 remains deprecated'
);
$doc =
  { name => 'Items', source => { table => 'items', fields => { id => [] } } };
is_deeply(
    errors($doc),
    [ { code => 'invalid_domain', path => [ 'source', 'fields', 'id' ] } ],
    'short form field prerequisite produces one accurate finding'
);
$doc                   = document();
$doc->{schema_version} = 1;
$doc->{source}{fields} = [undef];
my @warnings;
{
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    is_deeply(
        errors($doc),
        [ { code => 'invalid_domain', path => [ 'source', 'fields', 0 ] } ],
        'null field token is reported at its index'
    );
}
is_deeply( \@warnings, [], 'null token has no Perl warnings' );
$doc = document();
$doc->{source}{associations}{other} =
  { queryable => 'absent', owner_key => 'id', related_key => 'id' };
is_deeply(
    errors($doc),
    [
        {
            code => 'invalid_domain',
            path => [ 'source', 'associations', 'other', 'queryable' ]
        }
    ],
    'one missing queryable finding'
);
$doc = document();
$doc->{schemas}{other} = {
    source_table => 'other',
    primary_key  => 'id',
    columns      => { id => { type => 'integer', description => 'Id' } },
    associations => {}
};
$doc->{query_members}{ctes}{other} =
  { source => 'other', query => { select => ['id'] } };
ok(
    !grep( { $_->{code} eq 'unused_schema' }
        @{ Selecto::Domain->check($doc)->{warnings} } ),
    'QueryMember consumes its source schema'
);
$doc->{schemas}{other}{columns}{id}{items} = 'string';
ok(
    grep( { $_->{pointer} eq '/schemas/other/columns/id/items' }
        @{ Selecto::Domain->check($doc)->{errors} } ),
    'nested QueryMember source finding stays at submitted schema'
);
$doc = document();
$doc->{joins} = { map { $_ => {} } qw(a a.b ab c d) };
$doc->{default_selected}  = [ 'a.b.x', 'join.c.y', 'ab' ];
$doc->{required_selected} = [ 7, 'd' ];
is_deeply(
    [
        map  { $_->{path} }
        grep { $_->{code} eq 'unused_join' }
          @{ Selecto::Domain->check($doc)->{warnings} }
    ],
    [ [ 'joins', 'ab' ], [ 'joins', 'd' ] ],
    'a join is used only by a selection under its dotted prefix'
);
$doc->{joins} = { map { ( "j$_" => {} ) } 1 .. 20_000 };
$doc->{default_selected} = [ map {"x$_"} 1 .. 20_000 ];
my $started = time;
is(
    scalar( grep { $_->{code} eq 'unused_join' }
          @{ Selecto::Domain->check($doc)->{warnings} } ),
    20_000,
    'every join unused across a large selection'
);
cmp_ok( time - $started, '<', 20, 'unused joins are found without a pairwise scan' );
$doc = document();
$doc->{writes}{relationships}{children} = { domain => document() };
$doc->{writes}{relationships}{children}{domain}{writes}{fields}{name} =
  { updatable => JSON::PP::true, immutable => JSON::PP::true };
ok(
    !eval { Selecto::Domain->parse($doc); 1 },
    'nested v2 write conflict refused on load'
);
ok(
    grep(
        { $_->{pointer} eq
              '/writes/relationships/children/domain/writes/fields/name' }
        @{ Selecto::Domain->check($doc)->{errors} } ),
    'nested v2 admission retains full location'
);
my $adapter = Selecto::Domain->check( document(), adapter_config => '{' );
is( $adapter->{adapter_errors}[0]{pointer},
    '', 'adapter parsing uses its separate configuration finding list' );

my $dir = tempdir( CLEANUP => 1 );

sub file {
    my ( $name, $bytes ) = @_;
    my $path = "$dir/$name";
    open my $fh, '>:raw', $path or die $!;
    print $fh $bytes;
    close $fh;
    return $path;
}

sub cli {
    my @args   = @_;
    my $stderr = gensym;
    my $pid =
      open3( undef, my $stdout, $stderr, $^X, '-Ilib', 'bin/selecto-domain',
        'check', @args );
    my $out = do { local $/; <$stdout> };
    my $err = do { local $/; <$stderr> };
    waitpid( $pid, 0 );
    return ( $? >> 8, $out, $err );
}
my $unicode_file =
  file( encode_utf8("caf\xe9.json"), $json->utf8->encode( document() ) );
my ( $status, $out, $err ) = cli($unicode_file);
is( $status, 0, 'non-ASCII filename accepted' );
like( $out, qr/\Q@{[encode_utf8("caf\xe9.json")]}\E/, 'filename encoded once' );
my $invalid_utf8 = file( 'bytes.json', "\xff" );
( $status, $out, $err ) = cli( '--format', 'json', $invalid_utf8 );
is( $status, 2, 'undecodable UTF-8 is unreadable' );
my $result = JSON::PP->new->utf8->decode($out);
ok( $result->{unreadable} && $result->{file} eq $invalid_utf8,
    'single unreadable gives a defined object' );
like( $err, qr/bytes\.json/, 'unreadable message names the file' );
my $bad_file = file( 'bad.json', '{' );
( $status, $out, $err ) =
  cli( '--format', 'json', $bad_file, "$dir/absent.json" );
is( $status, 2, 'unreadable beats invalid' );
$result = JSON::PP->new->utf8->decode($out);
is( scalar(@$result), 2, 'multi-file array preserves unreadable positions' );
ok(
    !$result->[0]{valid} && $result->[1]{unreadable},
    'multi-file results retain input order'
);
my $adapter_file = file( 'adapter.json', '{' );
( $status, $out, $err ) =
  cli( '--adapter-config', $adapter_file, $unicode_file );
is( $status, 2, 'malformed adapter configuration is usage/unreadable' );
$doc = document();
$doc->{"bad\nkey"} = 1;
my $control_file = file( "line\nname.json", $json->encode($doc) );
( $status, $out, $err ) = cli($control_file);
like( $out, qr/line\\u000aname/, 'text filename controls escaped' );
like( $out, qr!/bad\\u000akey!,  'text pointer controls escaped' );
$doc = document();
$doc->{rules} = {
    schema      => 'selecto.data_rules.v1',
    normalizers => {},
    bindings    => {},
    definitions => {
        unique => {
            version => 1,
            test    => { op => 'collection.unique_by', paths => [ [undef] ] }
        }
    }
};
@warnings = ();
{
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    is_deeply(
        errors($doc),
        [
            {
                code => 'invalid_data_rules_contract',
                path =>
                  [ 'rules', 'definitions', 'unique', 'test', 'paths', 0, 0 ]
            }
        ],
        'null key inside nested semantic paths retains both indices'
    );
}
is_deeply( \@warnings, [], 'null nested semantic key has no warnings' );
for my $mutate (
    sub { $_[0]{components}{query_params} = undef },
    sub { $_[0]{source}{columns}{name}{computed} = { kind => undef } },
    sub {
        $_[0]{writes}{operations}{update}{enabled} = JSON::PP::true;
        $_[0]{editors}{main}{fields} =
          [ { field => 'name', nullable => undef } ];
    },
    sub {
        $_[0]{query_library}{segments}{filtered}{filters} =
          [ [ 'eq', undef, 1 ] ];
    },
    sub {
        $_[0]{source}{columns}{number} = {
            type        => 'integer',
            description => 'Number',
            computed    => { kind => 'expression', expression => [undef] }
        };
    }
  )
{
    $doc = document();
    $mutate->($doc);
    my @emitted;
    my $checked;
    {
        local $SIG{__WARN__} = sub { push @emitted, @_ };
        $checked = Selecto::Domain->check($doc)
    }
    ok( !$checked->{valid}, 'null declaration is refused' );
    is_deeply( \@emitted, [], 'null declaration emits no native warning' );
    ok(
        !grep( { grep { !defined($_) || ref($_) } @{ $_->{path} } }
            @{ $checked->{errors} } ),
        'all diagnostic path tokens remain strings or integers'
    );
}
my $collision = document();
$collision->{adapter_config} = 1;
my $separate = Selecto::Domain->check( $collision, adapter_config => '{' );
is_deeply [ map { $_->{pointer} } @{ $separate->{errors} } ],
  ['/adapter_config'],
  'submitted domain property stays in domain findings';
is_deeply [ map { $_->{pointer} } @{ $separate->{adapter_errors} } ], [''],
  'configuration findings cannot collide with domain paths';
ok !$separate->{valid} && !exists $separate->{fingerprint},
  'adapter refusal invalidates result';
for my $char ( 0x202a .. 0x202e, 0x2066 .. 0x2069, 0x200b, 0x00ad ) {
    my $path = file( Encode::encode_utf8( "format-" . chr($char) . ".json" ),
        JSON::PP->new->encode( document() ) );
    my $output = `$^X -Ilib bin/selecto-domain check "$path" 2>&1`;
    like $output, qr/\\u@{[sprintf('%04x', $char)]}/,
      'format character escaped';
}
my $config_path = file( 'refused-adapter.json',
    '{"adapter":"sqlite","context":{"role":"reader"}}' );
my $domain_path =
  file( 'adapter-domain.json', JSON::PP->new->encode( document() ) );
my $refusal =
`$^X -Ilib bin/selecto-domain check --adapter-config "$config_path" "$domain_path" 2>&1`;
is $? >> 8, 2, 'refused adapter exit remains 2';
like $refusal,
  qr/\[unsupported_feature\] Domain validation failed: unsupported_feature\./,
  'refused adapter prints its code and fixed message';
unlike $refusal, qr/Cannot read/, 'well-formed refusal is not an IO error';
done_testing;
