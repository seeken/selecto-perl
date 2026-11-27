use 5.034;
use strict;
use warnings;
use Test::More;
use Scalar::Util qw(blessed refaddr);
use Selecto::Error ();

is Selecto::Error::MISSING_TENANT_SCOPE(), 'missing_tenant_scope', 'tenant refusal has a discoverable constant';
is Selecto::Error::QUERY_ERROR(), 'query_error', 'driver refusal has a discoverable constant';
is Selecto::Error::DATABASE_FOREIGN_KEY_VIOLATION(), 'database_foreign_key_violation',
    'database refusal has its exact shared spelling';
is Selecto::Error::MISSING_OPTIONAL_FEATURE(), 'missing_optional_feature', 'optional feature refusal has a constant';
is Selecto::Error::ACTION_CAPABILITY_DENIED(), 'action_capability_denied', 'default capability refusals have constants';
is Selecto::Error::OPERATION_REJECTED(), 'operation_rejected', 'canonical fallback refusal has a constant';
is Selecto::Error::TENANT_SCOPE_MISSING(), 'tenant_scope_missing', 'inferred tenant refusal has a constant';
my $known = Selecto::Error->known_codes;
ok @$known > 0, 'the native code catalog is available';
subtest 'constants and known-code predicate agree' => sub {
    for my $code (@$known) {
        my $constant = Selecto::Error->can(uc($code));
        ok $constant, "constant for $code";
        is $constant->(), $code, 'constant retains wire spelling' if $constant;
        ok(Selecto::Error->is_known_code($code), 'catalog code is known');
    }
    done_testing;
};
$known->[0] = 'caller_changed';
ok !Selecto::Error->is_known_code('caller_changed'), 'catalog exports are detached';
ok !Selecto::Error->is_known_code(undef), 'undefined codes are not known';
ok !Selecto::Error->is_known_code([]), 'references are not known codes';

my $unknown = Selecto::Error->new(code => 'vendor.future-refusal.v2', message => 'Host supplied refusal',
    details => {sqlstate => 'ZZ777', field => 'label'});
ok blessed($unknown) && $unknown->isa('Selecto::Error'), 'unknown refusals retain their native family';
ok !$unknown->is_known_code, 'a future code is distinguishable without rejecting it';
is $unknown->code, 'vendor.future-refusal.v2', 'unknown native code is preserved exactly';
is $unknown->to_hash->{type}, 'vendor.future-refusal.v2', 'unknown code survives canonical error conversion';
is "$unknown", 'Host supplied refusal', 'unknown code errors remain stringifiable';
is_deeply $unknown->details, {sqlstate => 'ZZ777', field => 'label'}, 'safe unknown details survive';
my $caught = eval { die $unknown } // $@;
is refaddr($caught), refaddr($unknown), 'throwing preserves the blessed error identity';
my $known_error = Selecto::Error->new(code => Selecto::Error::QUERY_ERROR(), message => 'Execution failed');
ok $known_error->is_known_code, 'the predicate can inspect an error object';

subtest 'errors stay true even when their messages are false strings' => sub {
    for my $message ('', '0') {
        my $error = Selecto::Error->new(code => 'vendor.future-refusal.v2', message => $message);
        ok $error, 'an error is true in boolean context';
        is "$error", $message, 'stringification retains the exact message';
        is $error->to_hash->{type}, 'vendor.future-refusal.v2', 'the unknown code is preserved';
        my $caught;
        eval { die $error };
        if ($@) {
            $caught = $@;
        }
        is refaddr($caught), refaddr($error), 'the common eval/if ($@) guard catches the same object';
    }
};

subtest 'code constants support explicit Perl imports' => sub {
    my $named = eval q{
        package Local::NamedErrorCode;
        use Selecto::Error qw(MISSING_TENANT_SCOPE);
        MISSING_TENANT_SCOPE();
    };
    is $@, '', 'an individual constant imports successfully';
    is $named, 'missing_tenant_scope', 'the imported constant retains its wire spelling';

    my $tagged = eval q{
        package Local::AllErrorCodes;
        use Selecto::Error qw(:codes);
        1;
    };
    ok $tagged, 'the codes tag imports successfully';
    is $@, '', 'the codes tag has no import error';
    for my $code (@{Selecto::Error->known_codes}) {
        my $constant = Local::AllErrorCodes->can(uc($code));
        ok $constant, "the codes tag imports $code";
        is $constant->(), $code, 'the tag preserves the exact spelling' if $constant;
    }

    my $default = eval q{
        package Local::DefaultErrorCodes;
        use Selecto::Error;
        1;
    };
    ok $default, 'loading without imports succeeds';
    ok !Local::DefaultErrorCodes->can('QUERY_ERROR'), 'no constants are exported by default';
    my $unknown_import = eval q{
        package Local::UnknownErrorCode;
        use Selecto::Error qw(UNKNOWN_FUTURE_CODE);
        1;
    };
    ok !$unknown_import, 'an unknown import is rejected';
    like $@, qr/not exported/, 'unknown imports have the standard Exporter diagnostic';
    is Selecto::Error::MISSING_TENANT_SCOPE(), 'missing_tenant_scope',
        'fully qualified constants remain available';
};

done_testing;
