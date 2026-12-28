use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP ();
use Storable qw(dclone);
use Selecto;
use Selecto::SQLite;
use Selecto::Engine;
use Selecto::Domain::DSL;
use Selecto::FieldRules;
use Selecto::WriteRules;

sub raw {
    my ($field) = @_;
    $field //= {};
    my %val_col = ( type => 'string', %$field );
    return {
        schema_version => 3,
        name => 'Review',
        source => {
            source_table => 'items',
            rows => 'shared',
            primary_key => 'id',
            field_order => [qw(id value other)],
            columns => {
                id    => { type => 'string', write => ['insert'] },
                value => \%val_col,
                other => { type => 'string', write => ['insert', 'update'] },
            },
        },
        writes => {
            insert => {},
            update => {},
        },
    };
}
sub rules { Selecto::Domain->parse(raw($_[0]))->rules }
sub result { $_[0]->evaluate(stage => 'candidate', operation => 'update', subject => $_[1], @_[2..$#_]) }
sub code { my ($work) = @_; eval {$work->()}; return ref($@) ? $@->code : $@ ? 'untyped' : 'ok' }
sub contract {
    my ($test, $stage) = @_;
    return {schema => 'selecto.data_rules.v1', definitions => {check => {version => 1, test => $test}},
        normalizers => {}, bindings => {check => {subject => {scope => $stage // 'candidate', path => ['value']},
        rule => {id => 'check', version => 1}}}};
}

subtest 'finding 1: long text comparisons use text bounds' => sub {
    my $r = rules({write => ['insert', 'update'], rules => [{compare_field => {field => 'other', op => 'gt'}}]});
    for my $size (1027, 4096) {
        is(result($r, {value => 'b' x $size, other => 'a' x $size})->{disposition}, 'passed', "text $size bytes");
    }
    is(result($r, {value => 'b' x 4097, other => 'a'})->{disposition}, 'error', 'text ceiling retained');
};
subtest 'finding 2: action operation and impossible masks' => sub {
    for my $op (qw(insert update upsert delete)) {
        my $raw = raw();
        my %op_spec =
            $op eq 'delete' ? (delete => JSON::PP::true)
          : $op eq 'upsert' ? (conflict_target => ['id'], upsert => { id => '1', value => ['input', 'reason'] })
          :                   ($op => { value => ['input', 'reason'] });
        $raw->{actions}{remove} = {
            %op_spec,
            inputs => {
                reason => {
                    type      => 'string',
                    normalize => ['trim'],
                    rules     => [{ nonblank => JSON::PP::true }],
                },
            },
        };
        my $r = Selecto::Domain->parse($raw)->rules;
        is_deeply($r->{raw}{bindings}{'remove.reason.nonblank'}{operations}, [$op], "$op default");
        is($r->evaluate(stage => 'action_input', action => 'remove',
            operation => $op, subject => {reason => ' '})->{disposition}, 'failed', "$op enforces input");
        $raw->{actions}{remove}{inputs}{reason}{rules}[0]{on} = [$op eq 'delete' ? 'insert' : 'delete'];
        is(code(sub { Selecto::Domain->parse($raw) }), 'rule_never_applies', "$op impossible mask refuses");
    }
    is(code(sub {rules({rules => [{gt => 0, on => ['insert']}]})}), 'rule_never_applies', 'ungranted field has no writable operation');
    is(code(sub {rules({write => ['insert'],
        rules => [{gt => 0, on => ['update']}]})}), 'rule_never_applies', 'field impossible operation refuses');
};
subtest 'finding 3: string canonicalizes to text' => sub {
    my $a = rules({write => ['insert', 'update'], rules => [{type => 'text'}]});
    my $b = rules({write => ['insert', 'update'], rules => [{type => 'string'}]});
    is($a->canonical_json($a->{raw}), $b->canonical_json($b->{raw}), 'same canonical bytes');
    is($a->fingerprint, $b->fingerprint, 'same fingerprint');
    my $top = Selecto::DataRules->parse(contract({op => 'type.is', type => 'string'}));
    is($top->{raw}->{definitions}{check}{test}{type}, 'text', 'top-level alias too');
};
subtest 'finding 4: location pipeline independent of sibling rules' => sub {
    my $r = rules({write => ['insert', 'update'], normalize => ['trim', 'empty_to_null'], rules => [
        {present => JSON::PP::true, stage => 'input', on => ['insert']},
        {not_null => JSON::PP::true, stage => 'transaction', on => ['insert']} ]});
    my $r1 = result($r, {value => ' '});
    is_deeply($r1->{values}, {value => undef}, 'update normalizes even without applicable sibling');
    is_deeply(result($r, {value => ' '}, stage => 'input', operation => 'insert')->{values}, {value => ' '}, 'input does not replay candidate pipeline');
    is_deeply(result($r, {value => ' '}, stage => 'transaction', operation => 'insert',
        authoritative_stage => 'transaction')->{values}, {value => ' '}, 'transaction receives its value without replay');
    my $h = JSON::PP->new->decode(JSON::PP->new->encode($r->{raw}));
    ok(!exists($h->{bindings}{'value.present'}{normalizer}), 'short predicates have no normalizer');
    ok(exists($h->{bindings}{'value.normalize'}{normalizer}), 'dedicated normalization binding');
};
subtest 'finding 5: pending stage preserves values' => sub {
    for my $stage (qw(transaction evidence)) {
        my $c = contract({op => 'text.nonblank'}, $stage);
        $c->{normalizers}{trim} = {version => 1, steps => [{op => 'text.trim', profile => 'ascii_whitespace_v1'}]};
        $c->{bindings}{check}{normalizer} = {id => 'trim', version => 1};
        for my $value (' x ', 3) {
            my $out = result(Selecto::DataRules->parse($c), {value => $value}, stage => $stage);
            is($out->{disposition}, 'pending', "$stage pending");
            is_deeply($out->{values}, {value => $value}, "$stage unchanged");
            is_deeply($out->{outcomes}, [], 'obligation only');
        }
    }
};
subtest 'finding 6: fluent builders preserve declarations' => sub {
    my $d = Selecto::Domain::DSL->new;
    $d->source_column(value => type => 'string', write => ['insert'])
      ->column_rule(value => gt => 0)->normalize_column(value => 'trim')->normalize_column(value => 'lowercase')
      ->source_association(items => to => 'item', on => { id => 'parent_id' }, join => 'left', cardinality => 'many', owned => JSON::PP::true, min_items => 1, write => ['insert'])
      ->action(remove => delete => JSON::PP::true, inputs => { reason => { type => 'string', normalize => ['trim', 'lowercase'], rules => [{ nonblank => JSON::PP::true }] } });
    my $h = $d->overlay;
    is_deeply($h->{source}{columns}{value}{rules}, [{gt => 0}], 'field rules retained');
    is_deeply($h->{source}{columns}{value}{normalize}, ['trim','lowercase'], 'steps append');
    is($h->{source}{associations}{items}{min_items}, 1, 'association bounds retained');
    is_deeply($h->{actions}{remove}{inputs}{reason}{normalize}, ['trim','lowercase'], 'action inputs retained');
};
subtest 'finding 7: IDs retain JSON string identity' => sub {
    is(code(sub {rules({write => ['insert'], rules => [{gt => 0, id => 123}]})}), 'invalid_domain', 'short numeric ID refuses');
    for my $which (qw(rule normalizer action)) {
        my $c = contract({op => 'presence.required'});
        if ($which eq 'action') { $c->{bindings}{check}{subject} = {scope => 'action_input', path => ['value'], action => 42} }
        else { $c->{bindings}{check}{$which} = {id => 123, version => 1} }
        is(code(sub {Selecto::DataRules->parse($c)}), 'invalid_data_rules_contract', "$which numeric ID refuses");
    }
};
subtest 'finding 8: single-field when depth' => sub {
    is(code(sub {rules({write => ['insert', 'update'], rules => [{gt => 0, when => {all => [{field => 'other', present => JSON::PP::true}]}}]})}),
        'invalid_domain', 'multi-field when intentionally refused');
    my $condition = {present => JSON::PP::true};
    $condition = {not => $condition} for 1..16;
    is(code(sub {rules({write => ['insert', 'update'], rules => [{gt => 0, when => $condition}]})}), 'ok', '16 nested checks admitted');
    $condition = {not => $condition};
    isnt(code(sub {rules({write => ['insert', 'update'], rules => [{gt => 0, when => $condition}]})}), 'ok', '17 nested checks refused');
};
subtest 'finding 9: recursive preflight charges shared work' => sub {
    my $limits = Selecto::Limits->new;
    for my $test ({op => 'collection.sum', path => ['n'], min => 0},
                  {op => 'value.compare_path', path => ['other'], comparison => 'gt'}) {
        my $p = Selecto::RuleTest->compile($test, $limits);
        my $value = $test->{op} eq 'collection.sum' ? [{n => 1}, {n => 2}] : 2;
        my $work = 0;
        Selecto::RuleTest->preflight($p, $value, 1, $limits, {other => 1}, \$work);
        cmp_ok($work, '>=', 5, "$test->{op} charges traversal and recursive checks");
    }
};
subtest 'finding 10: explain fills canonical defaults' => sub {
    for my $pair ([{op => 'text.length', min => 1}, 'unit', 'unicode_scalar'],
        [{op => 'text.pattern', pattern => '[a-z]+', profile => 'ascii_v1', match => 'full'}, 'flags', []],
        [{op => 'number.range', min => 0, max => 2}, 'include_min', JSON::PP::true]) {
        my ($t,$key,$want) = @$pair;
        is_deeply(Selecto::DataRules->parse(contract($t))->explain->[0]{test}{$key}, $want, "$t->{op} default");
    }
};
subtest 'finding 11: INPUT never invokes legacy validator admission' => sub {
    require DBI;
    my $db = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {RaiseError => 1, PrintError => 0});
    $db->do('CREATE TABLE items(id TEXT PRIMARY KEY,value TEXT,other TEXT)');
    my $raw = raw({write => ['insert'], rules => [{nonblank => JSON::PP::true, stage => 'input'}]});
    my $e = Selecto::Engine->new(domain => Selecto::Domain->parse($raw), adapter => Selecto::SQLite->new(dbh => $db));
    no warnings 'redefine';
    local *Selecto::Write::FieldValidators::admit = sub {die 'legacy validator admission reached'};
    is(code(sub {$e->execute_write(Selecto::Write::Command->new(operation => 'insert', relation => 'items', assignments => {value => 'ok'}))}), 'ok', 'public write uses canonical rules only');
    is($db->selectrow_array('SELECT value FROM items'), 'ok', 'write committed');
    $db->disconnect;
};
done_testing;
