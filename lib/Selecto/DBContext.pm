package Selecto::DBContext;

use 5.034;
use strict;
use warnings;
use JSON::PP ();
use Selecto::Error ();

my %NEVER = map { $_ => 1 } qw(role session_authorization transaction_read_only statement_timeout client_encoding);
sub _fail { Selecto::Error->throw('invalid_db_context', $_[0]) }
sub _role { defined($_[0]) && !ref($_[0]) && $_[0] =~ /\S/ && index($_[0], "\0") < 0 }
sub _name { defined($_[0]) && !ref($_[0]) && $_[0] =~ /\A[a-zA-Z_][a-zA-Z_0-9]*(?:\.[a-zA-Z_][a-zA-Z_0-9]*)*\z/ }
sub _allowed {
    my ($self, $name) = @_;
    return 0 unless _name($name) && !$NEVER{lc $name};
    return scalar grep { /\.\z/ ? index($name, $_) == 0 : $name eq $_ }
      @{$self->{allowed_settings} // []};
}
sub configure {
    my ($class, $self) = @_;
    $self->{db_context} //= 'optional';
    _fail('db_context must be optional or required')
      unless !ref($self->{db_context}) && $self->{db_context} =~ /\A(?:optional|required)\z/;
    for my $key (qw(allowed_roles allowed_settings)) {
        $self->{$key} //= [];
        _fail('context allow lists must be arrays') unless ref($self->{$key}) eq 'ARRAY';
        for my $name (@{$self->{$key}}) {
            my $check = $name;
            $check =~ s/\.\z// if defined($check) && !ref($check) && $key eq 'allowed_settings';
            _fail('invalid context allow list name') unless ($key eq 'allowed_roles' ? _role($check) : _name($check))
              && ($key ne 'allowed_settings' || !$NEVER{lc $check});
        }
        $self->{$key} = [@{$self->{$key}}];
    }
    if (exists $self->{tenant_binding}) {
        my $b = $self->{tenant_binding};
        _fail('invalid tenant binding') unless ref($b) eq 'HASH'
          && !grep { $_ ne 'setting' && $_ ne 'path' } keys %$b;
        _fail('tenant binding setting must be allowed') unless _allowed($self, $b->{setting});
        _fail('tenant binding path must be a dotted JSON object path')
          if exists($b->{path}) && !_name($b->{path});
        $self->{tenant_binding} = {%$b};
    }
    return;
}
sub validate {
    my ($class, $self, $ctx) = @_;
    _fail('db_context must be an object') if defined($ctx) && ref($ctx) ne 'HASH';
    my $empty = !defined($ctx) || !keys %$ctx;
    Selecto::Error->throw('db_context_required', 'database context is required')
      if $empty && ($self->{db_context} // 'optional') eq 'required';
    return undef if $empty;
    Selecto::Error->throw('unsupported_feature', 'adapter cannot enforce database row policies')
      unless $self->name eq 'postgresql';
    _fail('unknown database context member') if grep { $_ ne 'role' && $_ ne 'settings' } keys %$ctx;
    my $role = $ctx->{role};
    _fail('database role is not declared') if exists($ctx->{role}) &&
      (!_role($role) || !grep { $_ eq $role } @{$self->{allowed_roles}});
    my $settings = $ctx->{settings} // {};
    _fail('settings must be an object') unless ref($settings) eq 'HASH';
    for my $name (keys %$settings) {
        _fail('database setting is not declared') unless _allowed($self, $name);
        _fail('database setting values must be defined scalars without NUL')
          if !defined($settings->{$name}) || ref($settings->{$name}) || index($settings->{$name}, "\0") >= 0;
    }
    return undef if !defined($role) && !keys %$settings && ($self->{db_context} // '') ne 'required';
    Selecto::Error->throw('db_context_required', 'database context is required')
      if !defined($role) && !keys %$settings;
    return { (defined($role) ? (role => "$role") : ()), settings => {map { $_ => "$settings->{$_}" } keys %$settings} };
}
sub bind_tenant {
    my ($class, $self, $ctx, $tenant) = @_;
    my $binding = $self->{tenant_binding};
    return unless $binding && $ctx;
    my $value = $ctx->{settings}{$binding->{setting}};
    if (exists $binding->{path}) {
        $value = eval { JSON::PP->new->decode($value // '') };
        for my $part (split /\./, $binding->{path}) {
            $value = ref($value) eq 'HASH' ? $value->{$part} : undef;
        }
    }
    Selecto::Error->throw('db_context_tenant_mismatch', 'database and Selecto tenant contexts must agree')
      unless defined($tenant) && defined($value) && !ref($value) && "$value" eq "$tenant";
    return;
}

1;
