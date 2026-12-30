use 5.034;
use strict;
use warnings;
use Test::More;
use JSON::PP     ();
use Scalar::Util qw(blessed);
use Storable     qw(dclone);
use lib 't/lib';
use TestDatabases ();
use Selecto;
use Selecto::Engine     ();
use Selecto::Expression ();

# An order does not show another tenant's item through its lines, which have no
# tenant of their own. The cases are data, the same in every runtime.

my @names = TestDatabases::names() or plan skip_all => 'no database driver is installed';
my $JSON  = JSON::PP->new->canonical->allow_nonref;
my $file  = do {
    open my $handle, '<:raw', 't/fixtures/owned_pairing_cases.json' or die $!;
    local $/;
    $JSON->decode(<$handle>);
};

my $x      = 'Selecto::Expression';
my $theirs = sub { return $x->eq( $_[0], 'theirs' ) };
my $rows   = sub {
    my ( $path, @children ) = @_;
    return $x->related_rows( $path,
        [ map { ref($_) ? { key => $_->[0], expression => $_->[1] } : $_ } @children ] );
};
my %FORMS = (
    'joined'           => sub { $_[0]->select('lines.item.name') },
    'joined two'       => sub { $_[0]->select('lines.parts.item.name') },
    'joined filter'    => sub { $_[0]->select('id')->where( $theirs->('lines.item.name') ) },
    'joined aggregate' => sub { $_[0]->select( $x->max('lines.item.name')->as('last') ) },
    'computed count'   => sub { $_[0]->select('their_lines') },
    'exists' => sub { $_[0]->select('id')->where( $x->exists( 'lines.item', $theirs->('name') ) ) },
    'exists in exists' => sub {
        $_[0]->select('id')
          ->where( $x->exists( 'lines', $x->exists( 'item', $theirs->('name') ) ) );
    },
    'exists on a joined field' =>
      sub { $_[0]->select('id')->where( $x->exists( 'lines', $theirs->('item.name') ) ) },
    'exists two' =>
      sub { $_[0]->select('id')->where( $x->exists( 'lines.parts.item', $theirs->('name') ) ) },
    'not exists' => sub {
        $_[0]->select('id')
          ->where( $x->not( $x->exists( 'lines.item', $theirs->('name') ) ) );
    },
    'collection' => sub {
        $_[0]->select(
            $rows->( 'lines', 'id', [ item => $rows->( 'lines.item', 'name' ) ] )->as('lines') );
    },
    'collection two' => sub {
        $_[0]->select(
            $rows->(
                'lines', 'id',
                [
                    parts => $rows->(
                        'lines.parts', 'id',
                        [ item => $rows->( 'lines.parts.item', 'name' ) ]
                    )
                ]
            )->as('lines')
        );
    },
    'retarget item'          => sub { $_[0]->retarget('lines.item')->select('name') },
    'retarget item two'      => sub { $_[0]->retarget('lines.parts.item')->select('name') },
    'retarget lines, joined' => sub { $_[0]->retarget('lines')->select( 'id', 'item.name' ) },
    'retarget lines, filter' =>
      sub { $_[0]->retarget('lines')->select('id')->where( $theirs->('item.name') ) },
    'retarget lines, exists' => sub {
        $_[0]->retarget('lines')->select('id')->where( $x->exists( 'item', $theirs->('name') ) );
    },
    'retarget lines, collection' =>
      sub { $_[0]->retarget('lines')->select( 'id', $rows->( 'item', 'name' )->as('item') ) },
    'retarget lines, count'  => sub { $_[0]->retarget('lines')->select( 'id', 'items' ) },
    'retarget parts, joined' => sub { $_[0]->retarget('lines.parts')->select('item.name') },
    'orders with items'      => sub { $_[0]->select( 'id', 'lines.item.name' ) },
    'orders with own item'   => sub { $_[0]->select( 'id', 'item.name' ) },
    'notes joined'           => sub { $_[0]->select('notes.name') },
    'notes exists' =>
      sub { $_[0]->select('id')->where( $x->exists( 'notes', $theirs->('name') ) ) },
    'notes collection' => sub { $_[0]->select( $rows->( 'notes', 'name' )->as('notes') ) },
    'retarget notes'   => sub { $_[0]->retarget('notes')->select('name') },
);

for my $name (@names) {
    for my $group ( @{ $file->{groups} } ) {
        subtest "$name: $group->{name}" => sub {
            my $dbh = TestDatabases::connect_to($name);
            $dbh->do($_) for @{ $group->{setup} };
            my $adapter = Selecto->adapter( $name => ( dbh => $dbh ) );
            for my $case ( @{ $group->{cases} } ) {
                my $refused = $case->{refused} // {};
                $refused = $refused->{perl} // $refused->{'*'} // {};
                my %who = map { ( $_ => 1 ) } keys %{ $case->{rows} }, keys %$refused;
                for my $who ( sort keys %who ) {
                    my $label    = "$case->{name}, tenant $who";
                    my $answer   = answer( $adapter, $group, $case, $who );
                    my $expected = $refused->{$who} // sorted( $case->{rows}{$who} );

                    # Perl reads no rows of a tenant without one.
                    $expected = 'missing_tenant_scope' if ref($expected) && !%{ $file->{limits}{$who} };
                    if ( !ref($answer) && $answer =~ /\Aunsupported_feature/ ) {
                        note "$label: $answer";
                        next;
                    }
                    is_deeply( $answer, $expected, $label )
                      or note explain $answer;
                }
            }
            $dbh->do("DROP TABLE $_") for @{ $group->{tables} };
        };
    }
}
done_testing;

# The sorted rows, or the code of the refusal.
sub answer {
    my ( $adapter, $group, $case, $who ) = @_;
    my $document = dclone( $group->{domain} );
    my $changes  = $case->{variant} ? $group->{variants}{ $case->{variant} } : [];
    for my $change (@$changes) {
        my ( $path, $value ) = @$change;
        my $part = $document;
        $part = $part->{$_} for @{$path}[ 0 .. $#$path - 1 ];
        $part->{ $path->[-1] } = $value;
    }
    my $rows = eval {
        my ( $filter, $tenant ) = @{ $file->{limits}{$who} }{qw(filter tenant)};
        my $domain = Selecto::Domain->parse($document);
        $domain = $domain->with_required_predicate(
            $x->all( map { $x->in( $_, $filter->{$_} ) } sort keys %$filter ) )
          if $filter;
        my $engine = Selecto::Engine->new(
            domain  => $domain,
            adapter => $adapter,
            ( defined $tenant ? ( scope => { tenant => $tenant } ) : () )
        );
        my $query = $engine->query;
        my $where = $case->{where} // {};
        $query = $query->where( $x->eq( $_, $where->{$_} ) ) for sort keys %$where;
        $engine->all( $FORMS{ $case->{form} }->($query) )->{rows};
    };
    return sorted($rows) if $rows;
    my $error = $@;
    return "died: $error" unless blessed($error) && $error->isa('Selecto::Error');
    return $error->details->{code} // $error->code
      if $error->code ne 'unsupported_feature' && $error->code ne 'query_error';
    return $error->code . ': ' . $error->message;
}

sub sorted {
    my ($rows) = @_;
    return [
        sort
        map { $JSON->encode( [ map { plain($_) } @$_ ] ) } @$rows
    ];
}

# Numbers of a driver may be strings, and collections JSON text.
sub plain {
    my ($value) = @_;
    return [ map { plain($_) } @$value ] if ref($value) eq 'ARRAY';
    return { map { ( $_ => plain( $value->{$_} ) ) } keys %$value } if ref($value) eq 'HASH';
    return $value unless defined $value;
    return plain( $JSON->decode($value) ) if !ref($value) && $value =~ /\A[\[{]/;
    return "$value";
}
