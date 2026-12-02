use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(refaddr);
use lib 't/lib';
use TestSelecto;
use Selecto;

# A minimal subclass of the recognized string wrapper: no tracing, rendering,
# or exception implementation is needed by normalization.
{
    package WrappedDriver::Exception;
    our @ISA = ('Mojo::Exception');
    use overload '""' => sub { $_[0]->message }, fallback => 1;
    sub new { bless {message => $_[1]}, $_[0] }
    sub message { $_[0]{message} }

    package WrappedDriver::Host;
    use overload '""' => sub { $_[0]{message} }, fallback => 1;
    sub message { $_[0]{message} }

    package WrappedDriver::Signal;
    our @ISA = ('WrappedDriver::Host');

    package WrappedDriver::Timeout;
    our @ISA = ('WrappedDriver::Host');

    package WrappedDriver::DBH;
    our @ISA = ('TestSelecto::DBH');
    sub state { $_[0]{state} // '' }
    sub err { $_[0]{errno} }
    sub fail {
        my ($self) = @_;
        $self->{state} = $self->{failure_state};
        $self->{errno} = $self->{failure_errno};
        $self->{errstr} = $self->{failure_message};
        die $self->{failure_text};
    }
    sub rollback {
        my ($self) = @_;
        $self->{state} = $self->{errno} = $self->{errstr} = '';
        return $self->SUPER::rollback;
    }
    sub prepare {
        my ($self, $sql) = @_;
        push @{$self->{prepared}}, $sql;
        return bless {owner => $self}, 'WrappedDriver::STH';
    }

    package WrappedDriver::STH;
    sub execute { $_[0]{owner}->fail }
    sub finish { $_[0]{owner}{state} = $_[0]{owner}{errstr} = ''; 1 }
}

sub caught {
    my ($work) = @_;
    return eval { $work->(); 1 } ? undef : $@;
}
sub wrapped {
    my ($class, $text) = @_;
    local $SIG{__DIE__} = sub { die ref($_[0]) ? $_[0] : $class->new($_[0]) };
    return caught(sub { die $text });
}
sub handle {
    my ($driver, $state, $errno, $message) = @_;
    my $dbh = WrappedDriver::DBH->new;
    $dbh->{Driver} = {Name => $driver};
    @{$dbh}{qw(state errno errstr)} = ($state, $errno, $message);
    @{$dbh}{qw(failure_state failure_errno failure_message)} = ($state, $errno, $message);
    $dbh->{failure_text} = "DBD::${driver}::st execute failed: $message at synthetic_fixture.pl line 42.\n";
    return $dbh;
}

my @cases = (
    ['Selecto::Adapter', 'Pg', '42703', 7, 'ERROR: synthetic missing column', 'query_error'],
    ['postgresql', 'Pg', '23514', 7, 'ERROR: new row violates check constraint "synthetic_check"', 'database_check_violation'],
    ['postgresql', 'Pg', '23505', 7, 'ERROR: duplicate key value violates unique constraint "synthetic_unique"', 'database_unique_violation'],
    ['postgresql', 'Pg', '23503', 7, 'ERROR: insert violates foreign key constraint "synthetic_fk"', 'database_foreign_key_violation'],
    ['postgresql', 'Pg', '23502', 7, 'ERROR: null value in column "name" of relation "items" violates not-null constraint', 'database_not_null_violation'],
    ['postgresql', 'Pg', '57014', 7, 'ERROR: canceling statement due to user request', 'query_error'],
    ['sqlite', 'SQLite', 'S1000', 19, 'UNIQUE constraint failed: items.name', 'database_unique_violation'],
    ['sqlite', 'SQLite', 'S1000', 19, 'CHECK constraint failed: synthetic_check', 'query_error'],
    ['duckdb', 'DuckDB', 'HY000', 1, 'Constraint Error: Duplicate key "name: synthetic" violates unique constraint.', 'database_unique_violation'],
    ['duckdb', 'DuckDB', 'HY000', 1, 'Constraint Error: CHECK constraint failed on table items', 'query_error'],
);
for my $backend (qw(mysql mariadb)) {
    push @cases, map { [$backend, 'MariaDB', @$_] } (
        ['23000', 1062, "Duplicate entry 'synthetic' for key 'synthetic_unique'", 'database_unique_violation'],
        ['23000', 1452, 'Cannot add or update a child row: a foreign key constraint fails', 'database_foreign_key_violation'],
        ['23000', 1048, "Column 'name' cannot be null", 'database_not_null_violation'],
        ['23000', 3819, "Check constraint 'synthetic_check' is violated.", 'database_check_violation'],
    );
}
sub adapter {
    my ($backend, $dbh) = @_;
    return bless {dbh => $dbh}, 'Selecto::Adapter' if $backend eq 'Selecto::Adapter';
    return Selecto->adapter($backend => (dbh => $dbh));
}

for my $case (@cases) {
    my ($backend, $driver, $state, $errno, $message, $code) = @$case;
    subtest "$backend $state/$errno" => sub {
        my $dbh = handle($driver, $state, $errno, $message);
        my $adapter = adapter($backend, $dbh);
        my $text = $dbh->{failure_text};
        my $bare = $adapter->normalize_error($text);
        is $bare->code, $code, 'bare driver error has the expected stable code';
        my $error = $adapter->normalize_error(wrapped('WrappedDriver::Exception', $text));
        is eval { $error->code }, $bare->code, 'hook-wrapped driver error has the same code';
        is eval { $error->message }, $bare->message, 'same public message';
        is_deeply scalar(eval { $error->details }), $bare->details, 'same structured details';
        is $error->details->{sqlstate}, '57014', 'cancellation keeps SQLSTATE'
            if $state eq '57014' && eval { $error->isa('Selecto::Error') };

        return if $backend eq 'Selecto::Adapter';

        # Even matching driver diagnostics cannot turn an arbitrary host class
        # into a driver exception. No stringification/message method is needed.
        for my $class (qw(WrappedDriver::Host WrappedDriver::Signal WrappedDriver::Timeout)) {
            my $host = bless {message => $text}, $class;
            is refaddr($adapter->normalize_error($host)), refaddr($host), 'host/signal/timeout identity survives driver-looking message';
        }
        my $timeout = Selecto::Error->new(code => 'query_deadline_exceeded', message => 'Deadline exceeded');
        is refaddr($adapter->normalize_error($timeout)), refaddr($timeout), 'native deadline identity survives';
        for my $alter (
            sub { $_[0]{state} = ''; $_[0]{errno} = undef },
            sub { $_[0]{errstr} = 'an older unrelated driver error' },
            sub { $_[0]{Driver}{Name} = 'Unrelated' },
        ) {
            my $other = handle($driver, $state, $errno, $message);
            my $a = adapter($backend, $other);
            $alter->($other);
            my $host = wrapped('WrappedDriver::Exception', $text);
            is refaddr($a->normalize_error($host)), refaddr($host), 'recognized host wrapper needs matching current driver evidence';
        }
        my $host = wrapped('WrappedDriver::Exception', "host callback mentions $text");
        is refaddr($adapter->normalize_error($host)), refaddr($host), 'a mention of driver text is not a driver failure';
    };
}

subtest 'real string wrapper under a die hook' => sub {
    plan skip_all => 'optional exception module is absent' unless eval { require Mojo::Exception; 1 };
    for my $case (@cases) {
        my ($backend, $driver, $state, $errno, $message) = @$case;
        my $dbh = handle($driver, $state, $errno, $message);
        my $a = adapter($backend, $dbh);
        my $bare = $a->normalize_error($dbh->{failure_text});
        my $e = $a->normalize_error(wrapped('Mojo::Exception', $dbh->{failure_text}));
        is eval { $e->code }, $bare->code, "$backend $state/$errno stable code";
        is_deeply scalar(eval { $e->details }), $bare->details, 'same details';
    }
};

subtest 'public engine query/write preserve hook and cleanup' => sub {
    my $dbh = handle('Pg', '23514', 7, 'ERROR: new row violates check constraint "synthetic_check"');
    my $engine = Selecto::Engine->new(adapter => Selecto->adapter(postgresql => (dbh => $dbh)),
        domain => TestSelecto::writable_domain(name => 'Items', table => 'items', fields => {id => 'integer', name => 'string'}));
    my @seen;
    local $SIG{__DIE__} = sub {
        push @seen, $_[0];
        die ref($_[0]) ? $_[0] : WrappedDriver::Exception->new($_[0]);
    };
    my $query_error = caught(sub { $engine->all($engine->query->select('id')) });
    is eval { $query_error->code }, 'database_check_violation', 'query uses the stable driver mapping';
    my $write_error = caught(sub { $engine->execute_write(Selecto::Write::Command->new(
        operation => 'update', relation => 'items', assignments => {name => 'after'},
        predicate => Selecto::Expression->eq('id', 7))) });
    is eval { $write_error->code }, 'database_check_violation', 'write uses the stable driver mapping';
    is_deeply $dbh->events, ['BEGIN', 'SET TRANSACTION ISOLATION LEVEL READ COMMITTED', 'ROLLBACK'], 'rollback handling is unchanged';
    is $dbh->state, '', 'normalization happened before rollback cleared driver state';
    my $callback = caught(sub { $engine->adapter->with_db_context(undef, sub { die "synthetic host callback\n" }) });
    isa_ok $callback, 'WrappedDriver::Exception', 'host callback still sees its die hook';
    ok scalar(grep { !ref($_) && /synthetic host callback/ } @seen), 'host hook observed the callback';
};

done_testing;
