use 5.034;
use strict;
use warnings;
use Test::More;
use File::Find ();
use File::Temp qw(tempfile);
use JSON::PP   ();
use Selecto;
use Selecto::API::EngineHandler;
use Selecto::API::Explorer;
use Selecto::BoundedQuery;
use lib 't/lib';
use TestPostgreSQL;
use TestReadClock;
use TestReadClockOracle ();

# A read whose compilation consults neither the zone nor today takes no clock
# sample. Compilers must therefore read both through _read_timezone and
# _read_today, which record the use.

my $x    = 'Selecto::Expression';
my $json = JSON::PP->new->canonical->allow_nonref->allow_blessed;

subtest 'compilers read the clock only through the recording accessors' => sub {
    # These set a read's clock, are handed one, or belong to an adapter that
    # always takes it. Every other file may compile a read that keeps none.
    # SQL/Keywords is only a list of reserved words, LOCALTIME among them.
    my %excluded = map {("lib/Selecto/$_.pm" => 1)} qw(
      Engine BoundedQuery CannedPage API/EngineHandler API/Explorer API/RemoteQuery API/Spa Write/LockedQuery
      Query Expression AsOf DateShortcut
      MySQLFamily MySQLFamily/DateFormat SQLite
      SQL/Keywords);

    # The keys, however they are reached, a query's own zone, an adapter's
    # configured today, either one read as a hash key, and the current time
    # of Perl or the database.
    my $clock = qr/\b_timezone\b|\b_selecto_read_clock\b|->timezone\b|->today\b|\{\s*'?(?:timezone|today)'?\s*\}|\bCURRENT_(?:DATE|TIME)|->_now\b|\blocaltime\b/;

    # Lines that set, sample or resolve the clock, ask whether one is needed, or
    # are the accessors themselves. Writes keep the database's own clock, but a
    # guard takes the zone once, at capture, for the times that it keeps, and its
    # comparisons carry it. CompileCache takes no comparison that does.
    my %expected = map {($_ => 1)} grep {length} map {s/\A\s+//r} split /\n/, <<'LINES';
        CompileCache render: $adapter->{_selecto_read_clock}{timezone} // '',
        DuckDB _compile_dialect_expression: local $self->{_timezone} = $timezone // $read_timezone;
        DuckDB _compile_dialect_expression: local $self->{_timezone} = $read_timezone;
        DuckDB _compile_dialect_expression: local $self->{_timezone};
        PostgreSQL _bounded_clock_scope_needed: && !(ref($self->{_selecto_read_clock}) eq 'HASH' && defined($self->{_selecto_read_clock}{today}))
        PostgreSQL _compile_dialect_expression: local $self->{_timezone} = $timezone // $read_timezone;
        PostgreSQL _compile_dialect_expression: local $self->{_timezone} = $read_timezone;
        PostgreSQL _compile_dialect_expression: local $self->{_timezone};
        PostgreSQL _read_clock_scope_needed: || (ref($self->{_selecto_read_clock}) eq 'HASH' && defined($self->{_selecto_read_clock}{today}))
        PostgreSQL _read_clock_scope_needed: || defined($query ? $query->timezone // $self->default_timezone : $self->default_timezone);
        PostgreSQL _read_clock_sql: : q{SELECT to_char(CURRENT_DATE, 'YYYY-MM-DD')};
        PostgreSQL _read_clock_sql: ? q{SELECT current_setting('TimeZone'), to_char(CURRENT_DATE, 'YYYY-MM-DD')}
        QueryEnforcement _as_read_in: $zone //= $adapter->read_clock->{timezone} if $local;
        QueryEnforcement as_read: my $zone = $query->timezone // ( $adapter && $adapter->default_timezone );
        ReadScope host: $adapter->{_selecto_nested_budget} || defined $clock->{today};
        ReadScope host: my $clock = $adapter->{_selecto_read_clock} // {};
        SQL _compile_literal_instant: local $self->{_timezone} = $read->{timezone} if $read;
        SQL _compile_mutation_expression: return 'CURRENT_TIMESTAMP' if $kind eq 'current_timestamp';
        SQL _compile_compare_operand: local $self->{_timezone} = $expression->arguments->[1]{timezone}
        SQL _constant_instant_sql: local $self->{_timezone} = undef;
        SQL _compile_expression: local $self->{_timezone} = $arguments->[2]{timezone}
        SQL _compile_single: // $self->{_selecto_read_clock}{timezone};
        SQL _compile_single: local $self->{_timezone} = $query->timezone
        SQL _compile_temporal_operand: return $elapsed ? 'CURRENT_TIMESTAMP' : $self->_read_date_sql($params);
        SQL _compile_truncated_bound: local $self->{_timezone} = $truncated->arguments->[2]
        SQL _compile_with_clock: $self->{_selecto_as_of}, $query->timezone );
        SQL _compile_without_clock: && !defined( $self->today )
        SQL _compile_without_clock: local $self->{_selecto_read_clock} =
        SQL _compile_write_instant: local $self->{_timezone} = $instant->{timezone};
        SQL _guard_instants: local $self->{_timezone} = $timezone;
        SQL _group_expression_key: $self->{_timezone},
        SQL _read_clock_sql: : 'SELECT CURRENT_DATE';
        SQL _read_clock_sql: ? q{SELECT current_setting('TimeZone'), CURRENT_DATE}
        SQL _read_date_sql: return 'CURRENT_DATE' unless defined $today;
        SQL _read_timezone: return $self->{_timezone};
        SQL _read_today: return $self->{_selecto_read_clock}{today};
        SQL _source_columns: { form => $forms->[$index], zone => $query->timezone };
        SQL _server_timestamp: return Selecto::AsOf->timestamp( Selecto::AsOf->_now );
        SQL compile: %{ $self->read_clock( timezone => $query->timezone ) };
        SQL compile: %{ $self->{_selecto_read_clock} } =
        SQL compile: local $self->{_selecto_read_clock} = $self->{_selecto_read_clock} // {};
        SQL compile: unless ( defined $self->{_selecto_read_clock}{today} ) {
        SQL compile: unless ( defined( $query->timezone // $self->default_timezone ) ) {
        SQL read_clock: $today = Selecto::AsOf->date( $today // Selecto::AsOf->_now, $zone );
        SQL read_clock: && (!defined($today) || Selecto::AsOf->date($today, $active->{timezone}) eq $active->{today});
        SQL read_clock: && (!defined($zone) || $zone eq $active->{timezone})
        SQL read_clock: my $active = $self->{_selecto_read_clock};
        SQL read_clock: my $today = $options{today} // $self->today;
        SQL read_clock: my $zone = $options{timezone} // $options{default_timezone}
        SQL read_clock: return {%$active} if ref($active) eq 'HASH' && defined($active->{today})
        SQL read_clock: return {timezone => $options{timezone} // $options{default_timezone}
        SQL resolve_read_query: $query->as_of, $query->timezone, $clock->{today}
        SQL resolve_read_query: $self->_admit_zoned( $query, $zoned, $clock->{timezone} );
        SQL resolve_read_query: // $self->read_clock( timezone => $query->timezone );
        SQL resolve_read_query: my $clock = $self->{_selecto_read_clock}
        SQL resolve_read_query: my $zoned = $query->use_timezone( $clock->{timezone} );
        SQL resolve_read_query: return $query unless defined $clock->{today};
        SQL resolve_read_query: unless ( defined $query->timezone ) {
LINES
    my (%found, %files);
    File::Find::find({no_chdir => 1, wanted => sub {$files{$_} = 1 if /\.pm\z/}}, 'lib/Selecto');
    is_deeply [grep {!$files{$_}} sort keys %excluded], [], 'every excluded file exists';
    for my $file (grep {!$excluded{$_}} sort keys %files) {
        open my $fh, '<', $file or die "$file: $!";
        my ($sub, $pod) = ('', 0);
        while (my $line = <$fh>) {
            last if $line =~ /\A__END__/;
            $pod = $1 ne 'cut' if $line =~ /\A=(\w+)/;
            $sub = $1 if $line =~ /\A\s*sub (\w+)/;
            next if $pod || $line =~ /\A\s*#/ || $line !~ $clock;
            $found{($file =~ s{\Alib/Selecto/|\.pm\z}{}gr) . " $sub: " . join ' ', split ' ', $line} = 1;
        }
        close $fh;
    }
    is_deeply [grep {!$expected{$_}} sort keys %found], [], 'no other line reads a zone or a date directly';
    is_deeply [grep {!$found{$_}} sort keys %expected], [], 'and every line expected to is there';
};

for my $backend (qw(postgresql duckdb)) {
    subtest $backend => sub {
        plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured'
          if $backend eq 'postgresql' && !TestPostgreSQL->configured;
        plan skip_all => 'DBD::DuckDB unavailable'
          if $backend eq 'duckdb' && !eval {require DBD::DuckDB; 1};
        my $db = TestReadClock::connect($backend);
        TestReadClock::setup($db);
        my $e = TestReadClock::engine($backend, $db);
        my $a = $e->adapter;

        # Counted in place: a subclass would always sample.
        my $samples = 0;
        my $class   = ref $a;
        my $sample  = $class->can('_sample_read_clock');
        no strict 'refs';
        no warnings 'redefine';
        local *{"${class}::_sample_read_clock"} = sub {++$samples; goto &$sample};
        my $sampled = sub {$samples = 0; $_[0]->(); return $samples};

        # The proof, checked from outside: a read that takes no sample compiles
        # to the same statement under every clock.
        for my $case (@{TestReadClock::cases($e)}) {
            my ($label, $query, $dependent) = @$case;
            my $statement;
            is $sampled->(sub {$statement = $e->compile($query)}), $dependent, "$label: samples";
            next if $dependent;
            my %shapes = (TestReadClockOracle::shape($statement) => 1);
            for my $clock (['UTC', '2026-12-31'], ['Asia/Tokyo', '2026-03-15'], ['Pacific/Kiritimati', '2028-02-29']) {
                local $a->{_selecto_read_clock} = {timezone => $clock->[0], today => $clock->[1]};
                $shapes{TestReadClockOracle::shape($e->compile($query))} = 1;
            }
            is scalar(keys %shapes), 1, "$label: one statement for every clock";
        }

        # Typed consumers get an instant as the driver has it.
        is $sampled->(sub {$e->compile($e->query->select('instant'), driver_values => 1)}), 1, 'an instant as a driver value samples';

        # A use that goes unrecorded, as TestReadClockOracle sees it.
        {
            my @reports;
            local $TestReadClockOracle::REPORT = sub {push @reports, @_};
            local *Selecto::SQL::_compile_without_clock = TestReadClockOracle::checked(Selecto::SQL->can('_compile_without_clock'));
            $e->compile($e->query->select($_)) for qw(id instant);
            is_deeply \@reports, [], 'the suite-wide check accepts a plain read and one that samples';
            local *Selecto::SQL::_read_timezone = sub {$_[0]{_timezone}};
            $e->compile($e->query->select('id'));
            is_deeply \@reports, [], 'and a plain read still, with an accessor that records nothing';
            $e->compile($e->query->select('day_hours'));
            cmp_ok scalar(@reports), '>', 0, 'but reports a zone read through it';
        }

        # A cached plan does not run the compiler again. (Only a domain without
        # computed fields is cached, and only for PostgreSQL.)
        my $stored = TestReadClock::engine($backend, $db, domain => Selecto::Domain->parse({name => 'Stored', schemas => {}, joins => {},
            source => {source_table => 'pf_clock', primary_key => 'id', fields => [qw(id instant)], associations => {},
                columns => {id => {type => 'integer'}, instant => {type => 'utc_datetime'}}}}));
        for my $case (['id', 0], ['instant', 1]) {
            my ($field, $dependent) = @$case;
            my $query = $stored->query->select('id')->where($x->eq('id', 1))->order_by($field);
            is $sampled->(sub {$stored->compile($query)}), $dependent, "ordered by $field: compile $_" for 1 .. 3;
        }

        # Nor does a plan from one session zone serve another.
        my ($session) = $db->selectrow_array(q{SELECT current_setting('TimeZone')});
        for my $zone (['UTC', '05:30'], ['Asia/Tokyo', '14:30'], ['America/Denver', '23:30'], ['UTC', '05:30']) {
            $db->do("SET TIME ZONE '$zone->[0]'");
            my $rows = $stored->all($stored->query->select('id', 'instant')->where($x->eq('id', 1)))->{rows};
            like $rows->[0][1], qr/[ T]$zone->[1]/, "an instant is shown in $zone->[0]";
        }
        $db->do("SET TIME ZONE '$session'");

        # A member builder may run its own read while the outer one compiles.
        # Neither read takes the other's need for the clock.
        {
            my $contract = $json->decode($json->encode(TestReadClock::domain()->contract));
            $contract->{query_members} = {ctes => {built => {query => {kind => 'declared_callback'},
                join => {owner_key => 'id', related_key => 'id', type => 'inner'}}}};
            my %filter = (plain => $x->eq('id', 4), dated => $x->date_shortcut('day', 'today'));
            my ($inner, $nested);
            my $builds = Selecto::Engine->new(domain => Selecto::Domain->parse($contract), adapter => $a, member_builders => {
                'ctes:built' => sub {
                    my ($engine) = @_;
                    $nested = $engine->all($engine->query->select('id')->where($filter{$inner}))->{rows};
                    return $engine->query->select('id');
                }});
            for my $case (['plain', 'plain', 0], ['plain', 'dated', 1], ['dated', 'plain', 1], ['dated', 'dated', 2]) {
                (my $outer, $inner, my $count) = @$case;
                my $rows;
                is $sampled->(sub {$rows = $builds->all($builds->query->select('id')->where($filter{$outer})->with_member('built'))->{rows}}),
                  $count, "$outer read around a $inner one: samples";
                is_deeply [$rows, $nested], [[[4]], [[4]]], 'and both answer';
            }
        }

        # A host callback may ask for the clock while the read compiles.
        {
            my $single = Selecto::SQL->can('_compile_query');
            local *Selecto::SQL::_compile_query = sub {$_[0]->read_clock; goto &$single};
            is $sampled->(sub {$e->compile($e->query->select('id'))}), 1, 'read_clock during a compilation counts as a use';
        }

        for my $policy (['domain policy', 'day'], ['joined policy', 'peer.day']) {
            my ($label, $field) = @$policy;
            my $governed = TestReadClock::engine($backend, $db,
                domain => TestReadClock::domain()->with_required_predicate($x->date_shortcut($field, 'today')));
            is $sampled->(sub {$governed->all($governed->query->select('id'))}), 1, "$label with a clock samples";
        }
        my $tenant = TestReadClock::engine($backend, $db, domain => TestReadClock::domain(tenant => 1), scope => {tenant => 7});
        my $rows;
        is $sampled->(sub {$rows = $tenant->all($tenant->query->select('id')->order_by('id'))->{rows}}), 0, 'a tenant policy needs no clock';
        is_deeply $rows, [[1], [2], [4]], 'and still scopes the read';

        # The sampled date is today only: now stays the current instant.
        $db->do(q{UPDATE pf_clock SET instant = CURRENT_TIMESTAMP - INTERVAL '90 minutes' WHERE id = 4});
        for my $case ([0, $x->eq('id', 4)], [1, $x->date_shortcut('day', 'this_year'), $x->eq('id', 4)]) {
            my ($dependent, @filters) = @$case;
            my $hours;
            is $sampled->(sub {$hours = $e->all($e->query->select('hours')->where($x->all(@filters)))->{rows}[0][0]}), $dependent,
              'elapsed hours need the clock only for the filter';
            cmp_ok abs($hours - 1.5), '<', 0.1, 'and end now';
        }

        # One sample serves the whole read; a later compilation that needs the
        # clock still gets it after one that did not.
        is $sampled->(sub {
            local $a->{_selecto_read_clock} = {};
            $e->compile($e->query->select('id'));
            $e->compile($e->query->select($_)) for qw(instant age);
        }), 1, 'a shared clock is sampled once, when first needed';

        my $result;
        is $sampled->(sub {$result = Selecto::API::EngineHandler->new->query($e, {select => ['id']})}), 1, 'a response with meta.timezone samples';
        ok $result->{meta}{timezone}, 'and carries it';
        my $published = Selecto::Engine->new(adapter => $a, domain => Selecto::Domain->parse({schema_version => 1, name => 'Published',
            domain_version => '1', domain_fingerprint => 'sha256:published', schemas => {}, joins => {},
            source => {source_table => 'pf_clock', primary_key => 'id', fields => ['id'], columns => {id => {type => 'integer'}}, associations => {}}}));
        is $sampled->(sub {
            $result = Selecto::API::Explorer->new(base_path => '/clock', id => 'clock', publication => 'clock', clock => '2026-03-15T03:30:00Z')
              ->request($published, {method => 'POST', path => '/clock/explorer-query', content_type => 'application/json',
                body => {format => 'selecto.explorer-query', format_version => 1, query => {select => ['id']}}});
        }), 1, 'so does Explorer';
        ok $json->decode($result->{body})->{meta}{timezone}, 'and carries it';
        {
            local $a->{today} = '2026-03-15T03:30:00Z';
            is $sampled->(sub {$e->compile($e->query->select('id'))}), 1, 'a configured clock keeps its sample of the zone';
        }
        {
            local $a->{default_timezone} = 'Asia/Tokyo';
            is $sampled->(sub {$e->compile($e->query->select('instant'))}), 0, 'a host default zone takes no sample';
        }
        is $sampled->(sub {$e->compile($e->query->select('instant')->use_timezone('Asia/Tokyo'))}), 0, 'nor does a query zone';
        is $sampled->(sub {eval {$e->compile($e->query->select('missing', 'instant'))}}), 0, 'a refusal comes before the sample';
        is $@->code, 'unknown_field', 'with its own code';

        # A compiler this library does not ship may read the clock its own way.
        {
            no strict 'refs';
            @{"TestReadClock::Other::${backend}::ISA"} = ($class);
            my $other = Selecto::Engine->new(domain => $e->domain,
                adapter => "TestReadClock::Other::$backend"->new(dbh => $db, temporary_relations => 1));
            is $sampled->(sub {$other->compile($other->query->select('id'))}), 1, 'an adapter subclass always samples';
        }

        # The statement kept from the clockless compile passed the same limits.
        my $deep = $e->query->select('id')->where($x->in('id', [1 .. 50]));
        my $limited = Selecto::Engine->new(domain => $e->domain, adapter => $a, limits => Selecto::Limits->new(max_generated_parameters => 49));
        is $sampled->(sub {eval {$limited->compile($deep)}}), 0, 'a limit refuses before the sample';
        is $@->code, 'invalid_query', 'with its own code';

        # A lost connection reports the same error whether the sample or the
        # read itself finds it.
        $db->disconnect;
        my @errors = map {
            my $query = $e->query->select('id')->where($_);
            eval {$e->all($query)};
            $json->encode([$@->code, $@->message, $@->details]);
        } $x->eq('id', 1), $x->date_shortcut('day', 'today');
        is $errors[0], $errors[1], 'a lost connection is the same error without the sample';
    };
}

subtest 'statements sent to PostgreSQL' => sub {
    plan skip_all => 'SELECTO_PERL_TEST_POSTGRES_URL is not configured' unless TestPostgreSQL->configured;
    my $db = TestReadClock::connect('postgresql');
    TestReadClock::setup($db);
    my $e = TestReadClock::engine('postgresql', $db);

    # The kinds of statement, in order, as the server receives them.
    my $sent = sub {
        my ($work) = @_;
        my ($fh, $path) = tempfile(UNLINK => 1);
        $db->pg_server_trace($fh);
        my $ok = eval {$work->(); 1};
        my $error = $@;
        $db->pg_server_untrace;
        close $fh;
        die $error unless $ok;
        open my $read, '<', $path or die $!;
        my $text = do {local $/; <$read>};
        close $read;
        return [map {/ping test/ ? 'ping' : /current_setting\('TimeZone'\)/ ? 'clock' : /pf_clock/ ? 'read' : /"(begin|rollback|savepoint)/i ? lc $1 : $_}
              $text =~ /\tF\t\d+\t(?:Query|Parse)\t([^\n]*)/g];
    };
    plan skip_all => 'this libpq does not trace messages by name' unless @{$sent->(sub {$db->do('SELECT 1')})};

    my $plain = $e->query->select('id')->where($x->eq('id', 1));
    my $dated = $e->query->select('id')->where($x->date_shortcut('day', 'today'));
    is_deeply $sent->(sub {$e->compile($plain)}), [], 'compiling a plain read sends nothing';
    is_deeply $sent->(sub {$e->all($plain)}), ['read'], 'a primary key read is one statement';
    is_deeply $sent->(sub {my $s = $e->stream($plain); 1 while $s->next}), ['read'], 'so is its stream';
    my @ping = $db->can('pg_transaction_status') ? () : ('ping');
    is_deeply $sent->(sub {$e->all($dated)}), [@ping, qw(begin clock rollback read)], 'a dated read samples once';
    is_deeply $sent->(sub {$e->all($plain->for_share)}), [@ping, qw(begin read rollback)], 'a row lock keeps its transaction without a sample';
    is_deeply $sent->(sub {$e->all($dated->for_share)}), [@ping, qw(begin clock read rollback)], 'and samples inside it when dated';
    $db->begin_work;
    is_deeply $sent->(sub {$e->all($plain)}), ['begin', 'read'], "a host's transaction gets only the read";
    $db->rollback;
    my $bounded = $sent->(sub {Selecto::BoundedQuery->all($e, $plain->limit(5))});
    is scalar(grep {$_ eq 'clock'} @$bounded), 0, 'a bounded read takes no sample';
    is scalar(grep {$_ eq 'begin'} @$bounded), 1, 'and keeps the transaction of its deadline';
    $db->disconnect;
};
done_testing;
