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

# A read whose compilation consults neither the zone nor today takes no clock
# sample. Compilers must therefore read both through _read_timezone and
# _read_today, which record the use.

my $x    = 'Selecto::Expression';
my $json = JSON::PP->new->canonical->allow_nonref->allow_blessed;

# Everything a statement carries, including what decodes its rows.
sub shape { return $json->encode({%{$_[0]}}) }

subtest 'compilers read the clock only through the recording accessors' => sub {
    my %expected = (
        # Lines that set, sample or resolve the clock, or ask whether one is needed.
        'SQL.pm' => {
            compile => 3, _compile_without_clock => 1, _compile_with_clock => 1, _compile_single => 2,
            read_clock => 2, _read_clock_sql => 2, resolve_read_query => 3,
            _read_timezone => 1, _read_today => 1, _group_expression_key => 1,
            # The database's own now, and its today once _read_today found none.
            _compile_temporal_operand => 1, _read_date_sql => 1,
            # Writes, which keep the database's own clock.
            _compile_mutation_expression => 1, _server_timestamp => 1,
        },
        'PostgreSQL.pm'   => {_bounded_clock_scope_needed => 1, _read_clock_scope_needed => 2, _read_clock_sql => 2},
        'CompileCache.pm' => {render => 1},
    );
    my $raw = qr/\{_timezone\}|\{_selecto_read_clock\}\{|->timezone\b|->today\b|\bCURRENT_(?:DATE|TIME)|->_now\b|\blocaltime\b/;
    my %found;
    # The other adapters always take the clock (_compile_without_clock), and
    # engines, handlers and writes are not compilers of a read.
    my @compilers = grep {-e} map {"lib/Selecto/$_"} qw(SQL.pm PostgreSQL.pm DuckDB.pm CompileCache.pm
        CollectionValues.pm QueryMember.pm QueryPolicy.pm QueryEnforcement.pm QueryBinding.pm Retarget.pm
        ValueExpression.pm RatioMeasures.pm Statement.pm Stream.pm);
    File::Find::find({no_chdir => 1, wanted => sub {push @compilers, $_ if /\.pm\z/}}, 'lib/Selecto/SQL');
    for my $file (@compilers) {
        open my $fh, '<', $file or die "$file: $!";
        my $sub = '';
        while (my $line = <$fh>) {
            last if $line =~ /\A__END__/;
            $sub = $1 if $line =~ /\A\s*sub (\w+)/;
            next if $line =~ /\A\s*#/ || $line =~ /\A\s*local \$self->\{_timezone\}(?:;| = \$timezone \/\/ \$read_timezone;)/;
            $found{$file =~ s{\Alib/Selecto/}{}r}{$sub}++ if $line =~ $raw;
        }
        close $fh;
    }
    is_deeply \%found, \%expected, 'no other line reads a zone or a date directly';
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
            my %shapes = (shape($statement) => 1);
            for my $clock (['UTC', '2026-12-31'], ['Asia/Tokyo', '2026-03-15'], ['Pacific/Kiritimati', '2028-02-29']) {
                local $a->{_selecto_read_clock} = {timezone => $clock->[0], today => $clock->[1]};
                $shapes{shape($e->compile($query))} = 1;
            }
            is scalar(keys %shapes), 1, "$label: one statement for every clock";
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
            for my $case (['plain', 'plain', 0], ['plain', 'dated', 1], ['dated', 'plain', 1], ['dated', 'dated', 1]) {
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
    is_deeply $sent->(sub {$e->all($dated)}), [qw(ping begin clock rollback read)], 'a dated read samples once';
    is_deeply $sent->(sub {$e->all($plain->for_share)}), [qw(ping begin read rollback)], 'a row lock keeps its transaction without a sample';
    is_deeply $sent->(sub {$e->all($dated->for_share)}), [qw(ping begin clock read rollback)], 'and samples inside it when dated';
    $db->begin_work;
    is_deeply $sent->(sub {$e->all($plain)}), ['begin', 'read'], "a host's transaction gets only the read";
    $db->rollback;
    my $bounded = $sent->(sub {Selecto::BoundedQuery->all($e, $plain->limit(5))});
    is scalar(grep {$_ eq 'clock'} @$bounded), 0, 'a bounded read takes no sample';
    is scalar(grep {$_ eq 'begin'} @$bounded), 1, 'and keeps the transaction of its deadline';
    $db->disconnect;
};
done_testing;
