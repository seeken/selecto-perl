use 5.034;
use strict;
use warnings;
use Test::More;
use Cpanel::JSON::XS ();
use File::Temp qw(tempdir);

# The command that finds the domains that no longer load: it says where and what to do,
# opens no database and changes nothing.

my $json = Cpanel::JSON::XS->new->utf8->canonical;
sub slurp { open my $in, '<:raw', $_[0] or die "$_[0]: $!"; local $/; return scalar <$in> }

my $cases = [ map { @{ $json->decode( slurp("t/fixtures/$_.json") )->{cases} } } qw(refused_on_load owner_key_compare_cases tenant_undeclared_cases) ];
my $dir   = tempdir( CLEANUP => 1 );
mkdir "$dir/$_" or die $! for qw(none domains);

# Any use of a database would end the command.
for my $module (qw(DBI DBD::Pg DBD::SQLite)) {
    my $path = $module =~ s{::}{/}gr;
    if ( $path =~ m{(.*)/} ) { mkdir "$dir/none/$1" }
    open my $out, '>', "$dir/none/$path.pm" or die $!;
    print $out "die 'the command used a database';\n";
    close $out;
}
my @files;
for my $index ( 0 .. $#$cases ) {
    push @files, sprintf '%s/domains/%03d.json', $dir, $index;
    open my $out, '>:raw', $files[-1] or die $!;
    print $out $json->encode( $cases->[$index]{document} );
    close $out;
    utime 1, 1, $files[-1];
}
my %before = map { ( $_ => slurp($_) ) } @files;
chmod 0555, "$dir/domains";

sub run_check {
    open my $in, '-|', $^X, "-I$dir/none", '-Ilib', 'bin/selecto-domain', 'check', '--tenant-paths', @_ or die $!;
    local $/;
    my $said = <$in>;
    close $in;
    return ( $said, $? >> 8 );
}

my ( $said, $status ) = run_check( '--format', 'json', @files );
is $status, 1, 'the status says that a domain is refused';
my $results = $json->decode($said);
is @$results, @$cases, 'one result for each file';
for my $index ( 0 .. $#$cases ) {
    my ( $case, $result ) = ( $cases->[$index], $results->[$index] );
    if ( !$case->{code} ) {
        is_deeply $result->{errors}, [], "$case->{id}: nothing is wrong";
        next;
    }
    my ($found) = grep { join( ' ', $_->{code}, @{ $_->{path} } ) eq join ' ', $case->{code}, @{ $case->{path} } } @{ $result->{errors} };
    ok $found, "$case->{id}: is found" or next;
    is $found->{pointer}, join( '', map { "/$_" } @{ $case->{path} } ), "$case->{id}: with its place";
    unlike $found->{suggestion} // '', qr/\A(?:Correct this declaration.*)?\z/, "$case->{id}: and what to do";
}

( $said, $status ) = run_check(@files);
is $status, 1, 'the text form has the same status';
is scalar( () = $said =~ /^\S+\.json: (?:valid|invalid)$/mg ), scalar(@$cases), 'and names each file';
is_deeply { map { ( $_ => slurp($_) ) } @files }, \%before, 'the files are as before';
is scalar( grep { ( stat $_ )[9] == 1 } @files ), scalar(@files), 'and were not written';
is_deeply [ glob "$dir/domains/*" ], \@files, 'there is no new file';
chmod 0755, "$dir/domains";

subtest 'a domain without a tenant' => sub {
    my %of   = map { ( $cases->[$_]{id} => $files[$_] ) } 0 .. $#$cases;
    my $line = 'NOTE No table of this domain declares a tenant column, so its tenant paths were not checked.';
    my $file = $of{'a domain without a tenant'};
    ( $said, $status ) = run_check( '--strict', $file );
    is $status, 0, 'the note does not change the status, strict or not';
    is $said, "$file: valid\n$line\n", 'one line says that no path was checked';
    ( $said, $status ) = run_check( '--format', 'json', $file );
    is_deeply $json->decode($said)->{notes}, [ $line =~ s/\ANOTE //r ], 'the JSON form says it too';
    is_deeply $json->decode($said)->{warnings}, [], 'and it is no warning';
    ( $said, $status ) = run_check( $of{'a joined table that says nothing'} );
    is $status, 0, 'a table that says nothing is a warning';
    unlike $said, qr/^NOTE/m, 'a domain with a tenant has no note';
    like $said, qr/^WARNING \/schemas\/product \[tenant_undeclared\].*whose rows products holds.*\n.*tenant_field.*"tenant_field": false.*"ownership": "owned"/m,
      'which names the three ways out';
    is( ( run_check( '--strict', $of{'a joined table that says nothing'} ) )[1], 1, 'strict counts the warning' );
};

# A domain that is written in Perl, as the page about this command writes it out.
subtest 'a domain in Perl' => sub {
    require Selecto::Domain;
    my ($document) = map { $_->{document} } grep { $_->{id} eq 'a count that says exactly' } @$cases;
    $document->{writes}{operations}{update} = { enabled => 1, bulk => 1, require_filter => 0, expected_cardinality => [ 'exactly', '2' ] };
    my $domain   = Selecto::Domain->parse($document);
    my $contract = $domain->contract_json;
    $contract->{source}{tenant_field} //= $domain->tenant_field if defined $domain->tenant_field;
    open my $out, '>:raw', "$dir/perl.json" or die $!;
    print $out Cpanel::JSON::XS->new->utf8->canonical->convert_blessed->encode($contract);
    close $out;
    my ( $said, $status ) = run_check("$dir/perl.json");
    is $status, 0, 'its document is valid as well' or diag $said;
    is $contract->{source}{tenant_field}, 'tenant_id', 'and has its tenant column';
};

done_testing;
