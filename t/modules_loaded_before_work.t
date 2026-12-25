use 5.034;
use strict;
use warnings;
use Test::More;
use File::Find ();
use lib 't/lib';
use Selecto;
use Selecto::SQLite ();
use TestSelecto;

# An exception of the host that lands while a module loads, as from its signal
# handler, reaches the host as text, and Perl refuses to load that module for
# the rest of the process. So no read and no write may load a module of Selecto.
my $interrupted = 0;
my $host = bless {}, 'Host::Timeout';
sub interrupt_load { $interrupted++; die $host }

subtest 'the first read and the first write load nothing' => sub {
    plan skip_all => 'DBD::SQLite is required' unless eval { require DBI; require DBD::SQLite; 1 };
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', undef, undef,
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE records (id INTEGER PRIMARY KEY, label TEXT)');
    my $domain = TestSelecto::writable_domain(
        name => 'Records', table => 'records', fields => {id => 'integer', label => 'string'});
    my $engine = Selecto::Engine->new(domain => $domain, adapter => Selecto::SQLite->new(dbh => $dbh));

    # From here on, the load of a module is interrupted once it has begun.
    local @INC = (sub {
        my (undef, $file) = @_;
        return unless $file =~ m{\ASelecto/};
        my $source = "BEGIN { main::interrupt_load() }\n1;\n";
        open my $handle, '<', \$source or die 'cannot open the source';
        return $handle;
    }, @INC);
    for my $id (1, 2) {
        my $failure = eval {
            $engine->transaction(sub {
                $_[0]->write->insert->assignments({id => $id, label => 'x'})->execute;
            });
            1;
        } ? undef : $@;
        is $failure, undef, "write $id runs";
    }
    is_deeply eval { $engine->all($engine->query->select('id'))->{rows} }, [[1], [2]], 'the read runs';
    is $interrupted, 0, 'no load was there to interrupt';
};

subtest 'every module that the library requires on its way is loaded' => sub {
    my %optional = (
        'Excel::Writer::XLSX' => 'only for exports to Excel',
        'DynaLoader' => 'only while Selecto::XS itself loads, and only where XSLoader does not find the library',
        'Selecto::Domain::Check::Paths' => 'only for the domain check, which no read, write or load of a domain runs',
    );
    require Selecto::API::EngineHandler;
    require Selecto::API::Spa;
    require Selecto::API::Explorer;
    require Selecto::PostgreSQL;
    require Selecto::MySQL;
    require Selecto::MariaDB;
    require Selecto::DuckDB;
    my %required;
    File::Find::find({no_chdir => 1, wanted => sub {
        return unless /\.pm\z/;
        open my $file, '<', $_ or die "cannot read $_";
        my $pod = 0;
        while (my $line = <$file>) {
            last if $line =~ /\A__END__/;
            $pod = $1 ne 'cut' if $line =~ /\A=(\w+)/;
            next if $pod || $line =~ /\A\s*#/;
            $required{$1} //= "$File::Find::name line $."
                while $line =~ /(?:\A|[\s{(;])require\s+([A-Z]\w*(?:::\w+)*)(?=\s*[;})])/g;
        }
    }}, 'lib');
    cmp_ok scalar(keys %required), '>', 50, 'the statements are found';
    for my $module (sort keys %required) {
        next if $optional{$module};
        (my $path = "$module.pm") =~ s{::}{/}g;
        ok $INC{$path}, "$module is loaded" or diag "required in $required{$module}";
    }
};

done_testing;
