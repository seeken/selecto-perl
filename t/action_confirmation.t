use 5.034;
use feature "state";
use strict;
use warnings;
use utf8;
use Test::More;
use DBI ();
use JSON::PP ();
use Mojo::URL ();
use POSIX ();
use Scalar::Util qw(blessed);
use Selecto;
use Selecto::Engine;
use Selecto::Domain;
use Selecto::Expression;
use Selecto::Write ();
use lib 't/lib';
use TestWait ();
use TestPostgreSQL ();

# An action whose domain asks for a person's yes runs only with one, and only
# if it still is what that person was shown (docs/confirmation.md).

my $TABLE = 'perl_confirm_orders';

sub outcome {
    my ($work) = @_;
    return 'done' if eval { $work->(); 1 };
    my $error = $@;
    return blessed($error) && $error->isa('Selecto::Error') ? $error->code : "died: $error";
}

sub contract {
    my ($confirmation, $change) = @_;
    my $why = {why => {type => 'string'}};
    my @confirmation = defined($confirmation) ? (confirmation => $confirmation) : ();
    my $raw = {
        schema_version => 3,
        name => 'Orders',
        source => {
            source_table => $TABLE,
            primary_key => 'id',
            rows => { tenant => 'tenant_id' },
            field_order => [qw(id tenant_id total price state note cost paid_at can_pay)],
            columns => {
                (map { $_ => {type => 'integer', ($_ eq 'tenant_id' || $_ eq 'cost' ? () : $_ eq 'id' ? (write => ['insert']) : (write => ['insert', 'update'])), ($_ eq 'cost' ? (hidden => JSON::PP::true) : ())} } qw(id tenant_id total cost)),
                (map { $_ => {type => 'string', write => ['insert', 'update']} } qw(state note)),
                price => {
                    type => 'decimal',
                    write => ['insert', 'update'],
                },
                paid_at => {
                    type => 'naive_datetime',
                    write => ['insert', 'update'],
                },
                can_pay => {
                    type => 'boolean',
                    computed => {
                        kind => 'predicate',
                        expression => ['eq', 'state', 'open'],
                    },
                },
            },
        },
        capabilities => {'orders.pay' => {operations => ['action', 'update']}},
        writes => {
            insert => {},
            update => {
                bulk => JSON::PP::true,
            },
            delete => {},
        },
        actions => {
            pay => {
                capability => 'orders.pay',
                targets => { min => 1, max => 1000 },
                if => [ ['eq', 'state', 'open'] ],
                @confirmation,
                inputs => $why,
                update => {state => 'paid', note => ['input', 'why']},
            },
            drop => {
                targets => { min => 1, max => 1000 },
                @confirmation,
                delete => JSON::PP::true,
            },
            order => {
                @confirmation,
                inputs => {id => {type => 'integer'}, total => {type => 'integer'}},
                insert => {id => ['input', 'id'], total => ['input', 'total'], state => 'open'},
            },
            note => {
                targets => { min => 1, max => 1000 },
                inputs => $why,
                update => {note => ['input', 'why']},
            },
        },
    };
    $change->($raw) if $change;
    return $raw;
}
sub orders { return Selecto::Domain->parse(contract(@_)) }

my $T = JSON::PP::true;
my @YES = (resolver => sub { 'enabled' });

# --- declaration ------------------------------------------------------------------

subtest 'a wrong declaration refuses the domain' => sub {
    my %wrong = (
        'a text' => 'Sure?', 'a list' => [], 'required as text' => {required => 'yes'},
        'required undefined' => {required => undef}, 'required 2' => {required => 2},
        'show as text' => {show => 'total'}, 'show empty' => {show => []},
        'show twice' => {show => [qw(total total)]}, 'show unknown' => {show => ['nope']},
        'show hidden' => {show => ['cost']}, 'show undefined' => {show => [undef]},
    );
    for my $name (sort keys %wrong) {
        is(outcome(sub { orders($wrong{$name}) }), 'invalid_domain', $name);
    }
    is(outcome(sub { orders($_) }), 'done', 'accepted')
        for {}, {required => $T}, {required => JSON::PP::false}, {required => $T, message => 'Pay?', show => [qw(total state)]},
        {required => $T, show => [qw(total can_pay)]};
    my $out = orders({required => $T})->contract_json->{actions}{pay}{confirmation}{required};
    ok(JSON::PP::is_bool($out) && $out, 'required leaves as a JSON true');
    ok(!exists(orders()->contract_json->{actions}{pay}{confirmation}), 'nothing is added without one');
};

# --- databases ----------------------------------------------------------------------

my %OPEN = (
    sqlite => sub {
        require File::Temp;
        state $dir = File::Temp->newdir;
        return DBI->connect("dbi:SQLite:dbname=$dir/orders.db", undef, undef,
            {RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_unicode => 1});
    },
    postgresql => sub { TestPostgreSQL->connect },
    (map {
        my $env = 'SELECTO_PERL_TEST_' . uc($_) . '_URL';
        ($_ => sub {
            my $url = Mojo::URL->new($ENV{$env});
            return DBI->connect('dbi:MariaDB:database=' . substr($url->path, 1) . ';host=' . $url->host . ';port=' . $url->port,
                $url->username, $url->password // '',
                {RaiseError => 1, PrintError => 0, AutoCommit => 1, mariadb_client_found_rows => 1});
        });
    } qw(mysql mariadb)),
);
my %READY = (
    sqlite => sub { eval { require DBD::SQLite; 1 } },
    postgresql => sub { TestPostgreSQL->configured && eval { require DBD::Pg; 1 } },
    (map { my $env = 'SELECTO_PERL_TEST_' . uc($_) . '_URL';
        ($_ => sub { ($ENV{$env} // '') ne '' && eval { require DBD::MariaDB; 1 } }) } qw(mysql mariadb)),
);
my %ADAPTER = (sqlite => 'Selecto::SQLite', postgresql => 'Selecto::PostgreSQL',
    mysql => 'Selecto::MySQL', mariadb => 'Selecto::MariaDB');

for my $backend (qw(sqlite postgresql mysql mariadb)) {
    subtest $backend => sub {
        plan skip_all => "$backend is not configured" unless $READY{$backend}->();
        eval "require $ADAPTER{$backend}; 1" or die $@;
        my ($dbh, $other) = map { $OPEN{$backend}->() } 1, 2;
        # So that rows do not come in the order of their keys by chance.
        if ($backend eq 'postgresql') { $dbh->do("SET enable_$_ = off") for qw(indexscan bitmapscan indexonlyscan) }
        my $time = $backend =~ /\Am/ ? 'DATETIME(6)' : 'TIMESTAMP';
        my $reset = sub {
            $dbh->do("DROP TABLE IF EXISTS $TABLE");
            $dbh->do("CREATE TABLE $TABLE (id INTEGER PRIMARY KEY, tenant_id INTEGER, total INTEGER,
                price DECIMAL(10,2), state VARCHAR(20), note VARCHAR(50), cost INTEGER, paid_at $time)");
            $dbh->do("INSERT INTO $TABLE VALUES (?, ?, 100, 12.50, 'open', ?, 5, '2026-12-24 10:00:00')", undef, @$_)
                for [1, 42, 'Grüße'], [2, 42, undef], [3, 7, undef], [4, 42, undef];
        };
        my $adapter = $ADAPTER{$backend}->new(dbh => $dbh);
        my $engine = sub { Selecto::Engine->new(domain => $_[0], adapter => $adapter, scope => {tenant => $_[1] // 42}) };
        my $value = sub { my ($field, $id) = @_; $other->selectrow_array("SELECT $field FROM $TABLE WHERE id = $id") };
        my $states = sub { join ' ', map { $value->('state', $_) // 'gone' } 1 .. 4 };
        my $orders = $engine->(orders({required => $T, show => [qw(total state)]}));
        my $plan = sub { my ($name, $target, $inputs, $on) = @_;
            ($on // $orders)->plan_action({action => $name, (defined($target) ? (target => $target) : ()), inputs => $inputs // {}}) };
        my $token = sub { my ($p, $on) = @_; ($on // $orders)->preview_action($p, @YES)->{review}{token} };
        my $run = sub { my ($p, $t, $on) = @_;
            ($on // $orders)->execute_action($p, @YES, confirmed => {by => 'dana', token => $t}) };

        subtest 'one row' => sub {
            $reset->();
            my $pay = $plan->('pay', 1, {why => 'due'});
            is(outcome(sub { $orders->execute_action($pay, @YES) }), 'action_needs_confirmation', 'not without a person');
            my $asked = 0;
            is(outcome(sub { $orders->execute_action($pay, resolver => sub { $asked++; 'enabled' }) }),
                'action_needs_confirmation', 'also with a resolver');
            is($asked, 0, 'refused before anybody is asked for the capability');
            my $grant = $orders->grant_action($pay, @YES);
            is(outcome(sub { $orders->execute_action($pay, grant => $grant) }), 'action_needs_confirmation', 'a grant is no person');
            my $shown = $orders->preview_action($pay, @YES);
            is_deeply([sort keys %{$shown->{review}}], [qw(row token)], 'one row and its token');
            is_deeply($shown->{review}{row}, {total => 100, state => 'open'}, 'the fields of show');
            like($shown->{review}{token}, qr/\Asc1:[\w-]{43}\z/, 'the token has no value in it');
            is($states->(), 'open open open open', 'nothing has changed');
            my $done = $orders->execute_action($pay, grant => $grant, confirmed => {by => 'dana', token => $shown->{review}{token}});
            is($done->{confirmed_by}, 'dana', 'the answer names the person; the refused grant was still good');
            is($done->{result}->affected_rows, 1, 'one row');
            is($states->(), 'paid open open open', 'paid');
            is(outcome(sub { $run->($pay, $shown->{review}{token}) }), 'action_confirmation_outdated', 'it does not apply any more');
            is(outcome(sub { $orders->preview_action($pay, @YES) }), 'cardinality_mismatch', 'nothing to show then');
        };

        subtest 'only what was shown' => sub {
            $reset->();
            my $pay = $plan->('pay', 1, {why => 'due'});
            my $good = $token->($pay);
            is($token->($pay), $good, 'the same row gives the same token');
            my $seven = $engine->(orders({required => $T, show => [qw(total state)]}), 7);
            my %other = (
                'another input' => [$plan->('pay', 1, {why => 'late'})], 'another row' => [$plan->('pay', 2, {why => 'due'})],
                'another action' => [$plan->('drop', 1)], 'a list with that row' => [$plan->('pay', {ids => [1]}, {why => 'due'})],
                'another tenant' => [$plan->('pay', 1, {why => 'due'}, $seven), $seven],
            );
            is(outcome(sub { $run->($other{$_}[0], $good, $other{$_}[1]) }), 'action_confirmation_outdated', $_) for sort keys %other;
            $dbh->do("UPDATE $TABLE SET note = 'x', cost = 6 WHERE id = 1");
            is($token->($pay), $good, 'a field that is not shown does not matter');
            $dbh->do("UPDATE $TABLE SET total = 101 WHERE id = 1");
            is(outcome(sub { $run->($pay, $good) }), 'action_confirmation_outdated', 'a shown field changed');
            is($states->(), 'open open open open', 'nothing has changed');
            $dbh->do("UPDATE $TABLE SET total = 100 WHERE id = 1");
            is(outcome(sub { $run->($pay, $good) }), 'done', 'the row is as shown again');
        };

        subtest 'without show, each stored field that is not hidden' => sub {
            $reset->();
            my $all = $engine->(orders({required => $T}));
            my $pay = $plan->('pay', 1, {why => 'due'}, $all);
            my $row = $all->preview_action($pay, @YES)->{review}{row};
            is_deeply([sort keys %$row], [qw(id note paid_at price state tenant_id total)], 'no hidden and no derived field');
            is($row->{note}, 'Grüße', 'as read');
            my $first = $token->($pay, $all);
            for my $change (["note = 'Grüsse'", "note = 'Grüße'"], ['note = NULL', "note = 'Grüße'"], ['price = 12.51', 'price = 12.50'],
                ["paid_at = '2026-12-24 10:00:01'", "paid_at = '2026-12-24 10:00:00'"]) {
                $dbh->do("UPDATE $TABLE SET $change->[0] WHERE id = 1");
                is(outcome(sub { $run->($pay, $first, $all) }), 'action_confirmation_outdated', $change->[0]);
                $dbh->do("UPDATE $TABLE SET $change->[1] WHERE id = 1");
            }
            $dbh->do("UPDATE $TABLE SET cost = 7 WHERE id = 1");
            is(outcome(sub { $run->($pay, $first, $all) }), 'done', 'a hidden field does not matter, and is not told');
        };

        subtest 'another tenant' => sub {
            $reset->();
            my $foreign = $plan->('pay', 3, {why => 'mine'});
            is(outcome(sub { $orders->preview_action($foreign, @YES) }), 'cardinality_mismatch', 'its row is not shown');
            my $seven = $engine->(orders({required => $T, show => [qw(total state)]}), 7);
            is(outcome(sub { $run->($foreign, $token->($foreign, $seven)) }), 'action_confirmation_outdated', 'nor changed with its token');
            my $list = $plan->('pay', {ids => [1, 3]}, {why => 'mine'});
            is(outcome(sub { $orders->preview_action($list, @YES) }), 'cardinality_mismatch', 'a list with its row shows none');
            unlike($@->message . JSON::PP->new->canonical->encode($@->details), qr/\b3\b/, 'and does not say which');
            my $host = Selecto::Engine->new(domain => orders({required => $T}), adapter => $adapter);
            is(outcome(sub { $host->preview_action($plan->('pay', 3, {why => 'mine'}, $host), @YES) }), 'missing_tenant_scope', 'host code without a tenant');
            is($states->(), 'open open open open', 'nothing has changed');
        };

        subtest 'a limit of the host' => sub {
            $reset->();
            my $limited = $engine->(orders({required => $T, show => ['total']})->with_required_predicate(
                Selecto::Expression->any(Selecto::Expression->eq('id', 2), Selecto::Expression->eq('id', 3))));
            my $one = $plan->('pay', 1, {why => 'x'}, $limited);
            is(outcome(sub { $limited->preview_action($one, @YES) }), 'cardinality_mismatch', 'a row outside is not shown');
            my $three = $plan->('pay', 3, {why => 'x'}, $limited);
            is(outcome(sub { $limited->preview_action($three, @YES) }), 'cardinality_mismatch', 'an OR opens no other tenant');
            my $two = $plan->('pay', 2, {why => 'x'}, $limited);
            is(outcome(sub { $run->($two, $token->($two, $limited), $limited) }), 'done', 'a row inside is');
        };

        subtest 'the owner of the row' => sub {
            $reset->();
            $dbh->do("UPDATE $TABLE SET note = 'dana' WHERE id = 1");
            my $owned = Selecto::Engine->new(adapter => $adapter, scope => {tenant => 42},
                write_context => {required_filters => [['note', 'dana']]},
                domain => orders({required => $T, show => ['total']}, sub {
                    my ($raw) = @_;
                    delete $raw->{source}{columns}{note}{write};
                    delete $raw->{actions}{$_} for qw(note order);
                    $raw->{actions}{pay}{update} = {state => 'paid'};
                    delete $raw->{actions}{pay}{inputs};
                }));
            is(outcome(sub { $owned->preview_action($plan->('pay', 2, {}, $owned), @YES) }), 'cardinality_mismatch',
                "somebody else's row is not shown");
            $dbh->do("UPDATE $TABLE SET note = 'DANA' WHERE id = 2");
            is(outcome(sub { $owned->preview_action($plan->('pay', 2, {}, $owned), @YES) }), 'cardinality_mismatch',
                'nor that of an owner who differs in case only');
            my $mine = $plan->('pay', 1, {}, $owned);
            is(outcome(sub { $run->($mine, $token->($mine, $owned), $owned) }), 'done', 'the own row is');
        };

        subtest 'a list' => sub {
            $reset->();
            my $pay = $plan->('pay', {ids => [4, 1, 2]}, {why => 'due'});
            my $review = $orders->preview_action($pay, @YES)->{review};
            is_deeply([sort keys %$review], [qw(rows token)], 'rows and one token');
            is(scalar(@{$review->{rows}}), 3, 'each row');
            $dbh->do("UPDATE $TABLE SET cost = 8 WHERE id = 1");
            my $named = $engine->(orders({required => $T, show => [qw(id total)]}));
            is_deeply([map { $_->{id} } @{$named->preview_action($plan->('pay', {ids => [4, 1, 2]}, {why => 'x'}, $named), @YES)->{review}{rows}}],
                [1, 2, 4], 'in the order of their keys');
            $dbh->do("UPDATE $TABLE SET total = 200 WHERE id = 1");
            my $exchange = $token->($pay);
            $dbh->do("UPDATE $TABLE SET total = CASE id WHEN 1 THEN 100 ELSE 200 END WHERE id IN (1, 2)");
            is(outcome(sub { $run->($pay, $exchange) }), 'action_confirmation_outdated', 'two rows exchanged what they show');
            my $before = $token->($pay);
            $dbh->do("UPDATE $TABLE SET total = 1 WHERE id = 4");
            is(outcome(sub { $run->($pay, $before) }), 'action_confirmation_outdated', 'one row changed');
            is($states->(), 'open open open open', 'then none is changed');
            my $now = $token->($pay);
            $dbh->do("DELETE FROM $TABLE WHERE id = 4");
            is(outcome(sub { $run->($pay, $now) }), 'action_confirmation_outdated', 'one row is gone');
            is($states->(), 'open open open gone', 'then none is changed');
            my $two = $plan->('pay', {ids => [2, 1]}, {why => 'due'});
            is($run->($two, $token->($two))->{result}->affected_rows, 2, 'both');
            is($states->(), 'paid paid open gone', 'and only those');
        };

        subtest 'delete and insert' => sub {
            $reset->();
            my $drop = $plan->('drop', 1);
            my $yes = $token->($drop);
            $dbh->do("UPDATE $TABLE SET total = 1 WHERE id = 1");
            is(outcome(sub { $run->($drop, $yes) }), 'action_confirmation_outdated', 'a changed row is not deleted');
            is($run->($drop, $token->($drop))->{result}->affected_rows, 1, 'the shown one is');
            my $order = $plan->('order', undef, {id => 9, total => 5});
            is_deeply([keys %{$orders->preview_action($order, @YES)->{review}}], ['token'], 'an insert has no row to show');
            is(outcome(sub { $orders->execute_action($order, @YES) }), 'action_needs_confirmation', 'and needs a person too');
            is(outcome(sub { $run->($plan->('order', undef, {id => 9, total => 6}), $token->($order)) }),
                'action_confirmation_outdated', 'for exactly these values');
            my $seven = $engine->(orders({required => $T}), 7);
            is(outcome(sub { $run->($plan->('order', undef, {id => 9, total => 5}, $seven), $token->($order), $seven) }), 'action_confirmation_outdated', 'not for another tenant');
            my $elsewhere = $engine->(orders({required => $T}, sub { $_[0]{source}{source_table} = "${TABLE}_old" }));
            is(outcome(sub { $run->($plan->('order', undef, {id => 9, total => 5}, $elsewhere), $token->($order), $elsewhere) }), 'action_confirmation_outdated', 'nor for another table');
            is(outcome(sub { $run->($order, $token->($order)) }), 'done', 'stored');
            is($value->('tenant_id', 9), 42, 'for the tenant');
        };

        subtest 'options' => sub {
            $reset->();
            my $pay = $plan->('pay', 1, {why => 'due'});
            my $good = $token->($pay);
            my %wrong = (text => 'dana', none => {}, 'no name' => {token => $good}, 'blank name' => {by => ' ', token => $good},
                'name is a list' => {by => ['dana'], token => $good}, 'no token' => {by => 'dana'}, 'other token' => {by => 'dana', token => 'yes'},
                'trailing newline' => {by => 'dana', token => "$good\n"}, 'false' => 0);
            is(outcome(sub { $orders->execute_action($pay, @YES, confirmed => $wrong{$_}) }), 'invalid_action_confirmation', $_)
                for sort keys %wrong;
            is(outcome(sub { $orders->preview_action($pay, @YES, confirmed => {by => 'dana', token => $good}) }),
                'invalid_action_confirmation', 'a preview is not confirmed');
            is(outcome(sub { $orders->execute_action($pay, @YES, review => 1) }), 'invalid_action_confirmation', 'an execution has no review');
            my $denied = 0;
            is(outcome(sub { $orders->preview_action($pay, resolver => sub { $denied++; 'disabled' }) }), 'action_capability_denied',
                'no row is shown to somebody who may not use the action');
            my $note = $plan->('note', 2, {why => 'hello'});
            ok(!exists($orders->preview_action($note)->{review}), 'an action that asks nobody shows no review');
            my $asked = $orders->preview_action($note, review => 1)->{review};
            ok($asked->{row}, 'unless the host asks for one');
            $dbh->do("UPDATE $TABLE SET note = 'changed' WHERE id = 2");
            is(outcome(sub { $orders->execute_action($note, confirmed => {by => 'dana', token => $asked->{token}}) }),
                'action_confirmation_outdated', 'and what the host passes is compared');
            is(outcome(sub { $orders->execute_action($note) }), 'done', 'nobody has to be named');
        };

        subtest 'the fluent and the planned form' => sub {
            $reset->();
            my $fluent = sub { $orders->action('pay')->target($_[0])->inputs(why => 'due') };
            is(outcome(sub { $fluent->(1)->execute(@YES) }), 'action_needs_confirmation', 'fluent');
            my $yes = $fluent->(1)->preview(@YES)->{review}{token};
            is($fluent->(1)->execute(@YES, confirmed => {by => 'dana', token => $yes})->{confirmed_by}, 'dana', 'fluent, confirmed');
            my $planned = Selecto::Action->planned_operation($orders->domain, {action => 'pay', target => 2, inputs => {why => 'due'}});
            is(outcome(sub { $planned->execute($orders, @YES) }), 'action_needs_confirmation', 'planned');
            $yes = $planned->preview($orders, @YES)->{review}{token};
            is($planned->execute($orders, @YES, confirmed => {by => 'dana', token => $yes})->{confirmed_by}, 'dana', 'planned, confirmed');
        };

        subtest 'in a transaction of the host' => sub {
            $reset->();
            my $pay = $plan->('pay', 1, {why => 'due'});
            my $yes = $token->($pay);
            is(outcome(sub { $orders->transaction(sub { $run->($pay, $yes, $_[0]); die Selecto::Error->new(code => 'later', message => 'x') }) }),
                'later', 'a later failure');
            is($states->(), 'open open open open', 'undoes the action');
            is(outcome(sub { $orders->transaction(sub { $run->($pay, $yes, $_[0]) }) }), 'done', 'runs within it');
            is($states->(), 'paid open open open', 'and is kept');
        };

        subtest 'a row that another session is changing' => sub {
            $reset->();
            my $pay = $plan->('pay', 1, {why => 'due'});
            my $yes = $token->($pay);
            $other->do($backend eq 'sqlite' ? 'BEGIN IMMEDIATE' : 'BEGIN');
            $other->do("UPDATE $TABLE SET total = 5 WHERE id = 1");
            if ($backend eq 'sqlite') {
                $dbh->sqlite_busy_timeout(50);
                isnt(outcome(sub { $run->($pay, $yes) }), 'done', 'SQLite does not wait');
                $other->do('COMMIT');
            }
            else {
                # The change is committed while the action waits for the row.
                pipe(my $reader, my $writer) or die "pipe: $!";
                my $pid = fork() // die "fork: $!";
                if (!$pid) {
                    $_->{InactiveDestroy} = 1 for $dbh, $other;
                    close $reader;
                    my $own = $OPEN{$backend}->();
                    TestWait::announce($writer, $own);
                    my $mine = Selecto::Engine->new(domain => $orders->domain, adapter => $ADAPTER{$backend}->new(dbh => $own), scope => {tenant => 42});
                    my $code = outcome(sub { $run->($mine->plan_action({action => 'pay', target => 1, inputs => {why => 'due'}}), $yes, $mine) });
                    require POSIX;
                    POSIX::_exit($code eq 'action_confirmation_outdated' ? 0 : $code eq 'done' ? 3 : 4);
                }
                close $writer;
                ok(TestWait::blocked($reader, $other), 'the action waits for the changed row');
                $other->do('COMMIT');
                waitpid($pid, 0);
                is($? >> 8, 0, 'and then finds the row changed');
            }
            is($states->(), 'open open open open', 'nothing was paid');
        };

        $dbh->do("DROP TABLE $TABLE");
        $_->disconnect for $dbh, $other;
    };
}

subtest 'what cannot be confirmed' => sub {
    plan skip_all => 'DBD::SQLite is not installed' unless $READY{sqlite}->();
    my $dbh = $OPEN{sqlite}->();
    my $upsert = orders({required => $T}, sub {
        my ($raw) = @_;
        $raw->{writes}{upsert} = {conflict_targets => [[qw(tenant_id id)]]};
        $raw->{actions} = {save => {confirmation => {required => $T},
            conflict_target => [qw(tenant_id id)], upsert => {id => 1, note => 'x'}}};
    });
    my $engine = Selecto::Engine->new(domain => $upsert, adapter => Selecto::SQLite->new(dbh => $dbh), scope => {tenant => 42});
    my $plan = $engine->plan_action({action => 'save'});
    is(outcome(sub { $engine->preview_action($plan) }), 'action_confirmation_unsupported', 'an upsert has no review');
    is(outcome(sub { $engine->execute_action($plan) }), 'action_needs_confirmation', 'and does not run without one');
    my $local = Selecto::Engine->new(domain => orders({required => $T}), adapter => Local::Unlocked->new(dbh => $dbh), scope => {tenant => 42});
    is(outcome(sub { $local->preview_action($local->plan_action({action => 'drop', target => 1})) }), 'write_capability_missing',
        'a database whose rows Selecto cannot lock and compare');
};

{
    package Local::Unlocked;
    BEGIN { require Selecto::SQLite; our @ISA = ('Selecto::SQLite') }
    sub name { 'duckdb' }
}

done_testing;
