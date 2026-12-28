use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Selecto;

sub raw {
    my ($n) = @_;
    my @fields = map { 'f' . $_ } 1 .. $n;
    return {
        schema_version => 3,
        name => 'Synthetic_wide_writes',
        label => 'Synthetic wide writes',
        source => {
            source_table => 'items',
            rows => 'shared',
            primary_key => 'f1',
            unique_keys => { identity => ['f1'] },
            field_order => \@fields,
            columns => {
                map {($_ => {type => 'integer', write => ['insert'], required => JSON::PP::true})} @fields,
            },
        },
        writes => {
            insert => {},
        },
    };
}
sub engine {
    return Selecto::Engine->new(domain => Selecto::Domain->parse($_[0]),
        adapter => Selecto->adapter(postgresql => (dbh => bless({}, 'WriteSnapshots::NoDatabase'))));
}
sub command {
    my ($n) = @_;
    return Selecto::Write::Command->new(operation => 'insert', relation => 'items',
        assignments => {map {('f'.$_ => '9223372036854775807')} 1 .. $n});
}
sub error {
    my ($work) = @_;
    return undef if eval { $work->(); 1 };
    die $@ unless ref($@) eq 'Selecto::Error';
    return $@;
}

for my $n (10, 100, 1000) {
    subtest "$n required fields retain exact values and sorted omissions" => sub {
        my $e = engine(raw($n));
        my $c = command($n);
        my $g = $e->governed_write($c);
        is_deeply($g->assignments, $c->assignments, 'all exact integers survive governance');
        my $s = $e->adapter->_compile_write($g);
        is_deeply($s->{params}, [('9223372036854775807') x $n], 'all SQL parameters retain exact integers');
        my $values = $c->assignments;
        delete @{$values}{qw(f2 f3)};
        my $bad = $c->with_assignments($values);
        my $err = error(sub {$e->governed_write($bad)});
        is($err->code, 'missing_required_write_fields', 'missing fields still refused');
        is_deeply($err->details->{fields}, [qw(f2 f3)], 'all omissions have their original sorted order');
    };
}

subtest 'each command and preview owns its metadata and assignments' => sub {
    my $e = engine(raw(10));
    my $original = command(10);
    my $first = $e->governed_write($original);
    my $second = $e->governed_write($original);
    $first->{metadata}{__selecto_insert_types}{f1} = 'string';
    $first->{metadata}{__selecto_unique_keys}{identity}[0] = 'f2';
    $first->{assignments}{f1} = '1';
    is($second->assignments->{f1}, '9223372036854775807', 'one delivered command cannot alter another');
    is($second->metadata->{__selecto_insert_types}{f1}, 'integer', 'type metadata is not shared');
    is_deeply($second->metadata->{__selecto_unique_keys}{identity}, ['f1'], 'unique identity metadata is not shared');
    my $preview = $e->adapter->_compile_write($second);
    $preview->{params}[0] = 'changed by preview consumer';
    is($second->assignments->{f1}, '9223372036854775807', 'preview does not own the command values');
    $original->{assignments}{f1} = '2';
    is($second->assignments->{f1}, '9223372036854775807', 'later caller edits do not change composed output');
    my $third = $e->governed_write(command(10));
    is($third->metadata->{__selecto_insert_types}{f1}, 'integer', 'later writes read their own correct domain types');
    is_deeply($third->metadata->{__selecto_unique_keys}{identity}, ['f1'], 'later writes retain the domain identity');
};

subtest 'a new domain governs the next write on the same engine' => sub {
    my $e = engine(raw(10));
    $e->governed_write(command(10));
    my $changed = raw(10);
    delete $changed->{source}{columns}{f2}{write};
    delete $changed->{source}{columns}{f2}{required};
    $e->{domain} = Selecto::Domain->parse($changed);
    my $err = error(sub {$e->governed_write(command(10))});
    is($err->code, 'write_field_not_writable', 'a prior success cannot authorize a changed domain');
    is($err->details->{field}, 'f2', 'the changed field is identified');
};

subtest 'prepared evidence stays tied to its domain and command' => sub {
    my $e = engine(raw(10));
    my $c = $e->write_command(operation => 'insert', assignments => command(10)->assignments);
    ok(Selecto::WriteRules->verify_write_command($e, $c), 'original preparation is recognized');
    my $different = raw(10);
    $different->{name} = 'Another_domain_with_identical_writable_fields';
    my $err = error(sub {Selecto::WriteRules->verify_write_command(engine($different), $c)});
    is($err->code, 'invalid_write', 'identical assignments cannot borrow another domain preparation');
    $c->{assignments}{f1} = '2';
    $err = error(sub {Selecto::WriteRules->verify_write_command($e, $c)});
    is($err->code, 'invalid_write', 'caller edits invalidate original preparation');
};

{
    package WriteSnapshots::PreviewAdapter;
    use parent 'Selecto::SQLite';
    sub preview_write {
        my ($self, $command) = @_;
        my $result = $self->SUPER::preview_write($command);
        $command->{metadata}{__selecto_insert_types}{f1} = 'string';
        $command->{metadata}{__selecto_unique_keys}{identity}[0] = 'f2';
        $command->{assignments}{f1} = 'changed by adapter';
        return $result;
    }
}
subtest 'an adapter preview cannot change later command facts' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless eval {require DBD::SQLite; 1};
    require DBI;
    my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
        {RaiseError => 1, PrintError => 0, AutoCommit => 1});
    $dbh->do('CREATE TABLE items(f1 INTEGER PRIMARY KEY, ' .
        join(', ', map {'f'.$_.' INTEGER'} 2 .. 10) . ')');
    my $e = Selecto::Engine->new(domain => Selecto::Domain->parse(raw(10)),
        adapter => WriteSnapshots::PreviewAdapter->new(dbh => $dbh));
    my $c = command(10);
    my $first = $e->preview_write($c);
    my $second = $e->preview_write($c);
    is_deeply($second, $first, 'adapter edits cannot poison the next preview');
    is($c->assignments->{f1}, '9223372036854775807', 'adapter cannot change the caller input');
    is_deeply($e->domain->writes->{unique_keys}{identity}, ['f1'], 'adapter cannot change domain facts');
    $dbh->disconnect;
};

done_testing;
