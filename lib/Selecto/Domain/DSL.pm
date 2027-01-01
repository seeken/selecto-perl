package Selecto::Domain::DSL;

use 5.034;
use strict;
use warnings;
use Selecto::DieScope           ();
use Selecto::Domain::V3::Decode ();
use Selecto::Error              ();

# Fluent Domain v3 overlay / document fragment builder.

sub new {
    my ($class) = @_;
    return bless { fragment => {} }, $class;
}

sub define {
    my ( $class, $callback ) = @_;
    Selecto::Error->throw( 'invalid_domain_overlay',
        'overlay DSL requires a callback' )
      unless ref($callback) eq 'CODE';
    my $dsl = $class->new;
    Selecto::DieScope::host( $callback, $dsl );
    return $dsl->overlay;
}

sub overlay { return Selecto::Domain::V3::Decode->copy( $_[0]->{fragment} ) }
sub build   { return $_[0]->overlay }

sub _copy { return Selecto::Domain::V3::Decode->copy( $_[0] ) }

sub _config {
    my ( $label, @args ) = @_;
    return _copy( $args[0] ) if @args == 1 && ref( $args[0] ) eq 'HASH';
    Selecto::Error->throw( 'invalid_domain_overlay',
        "$label requires a hash or key/value pairs" )
      if @args % 2 != 0;
    my %h = @args;
    return _copy( \%h );
}

sub _name {
    my ( $name, $label ) = @_;
    Selecto::Error->throw( 'invalid_domain_overlay',
        "$label name must be a non-empty string" )
      unless defined($name) && !ref($name) && length($name);
    return "$name";
}

sub _hash_path {
    my ( $self, $path ) = @_;
    my $cur = $self->{fragment};
    for my $k (@$path) {
        $cur->{$k} //= {};
        Selecto::Error->throw( 'invalid_domain_overlay',
            "$k must be an object" )
          unless ref( $cur->{$k} ) eq 'HASH';
        $cur = $cur->{$k};
    }
    return $cur;
}

sub _named_path {
    my ( $self, $path, $name, @config ) = @_;
    $name = _name( $name, $path->[-1] );
    my $target = $self->_hash_path($path);
    $target->{$name} = _config( "$path->[-1] $name", @config );
    return $self;
}

sub _append_list {
    my ( $self, $path, @items ) = @_;
    my @parent = @$path;
    my $key    = pop @parent;
    my $holder = $self->_hash_path( \@parent );
    $holder->{$key} //= [];
    push @{ $holder->{$key} }, map { _copy($_) } @items;
    return $self;
}

# Top-level v3 keys
sub schema_version {
    my ( $self, $v ) = @_;
    $self->{fragment}{schema_version} = 0 + $v;
    return $self;
}
sub name { my ( $self, $v ) = @_; $self->{fragment}{name} = "$v"; return $self }

sub domain_version {
    my ( $self, $v ) = @_;
    $self->{fragment}{domain_version} = "$v";
    return $self;
}

sub label {
    my ( $self, $v ) = @_;
    $self->{fragment}{label} = "$v";
    return $self;
}

sub description {
    my ( $self, $v ) = @_;
    $self->{fragment}{description} = "$v";
    return $self;
}

sub tenants {
    my ( $self, $v ) = @_;
    $self->{fragment}{tenants} = "$v";
    return $self;
}

sub section {
    my ( $self, $name, $value ) = @_;
    $self->{fragment}{ _name( $name, 'section' ) } = _copy($value);
    return $self;
}

# Source & schemas
sub source {
    my ( $self, @config ) = @_;
    my $cfg = _config( 'source', @config );
    my $dst = $self->_hash_path( ['source'] );
    $dst->{$_} = $cfg->{$_} for keys %$cfg;
    return $self;
}

sub rows {
    my ( $self, $rows ) = @_;
    $self->_hash_path( ['source'] )->{rows} = _copy($rows);
    return $self;
}

sub source_column {
    my $s = shift;
    return $s->_named_path( [ 'source', 'columns' ], @_ );
}

sub source_association {
    my $s = shift;
    return $s->_named_path( [ 'source', 'associations' ], @_ );
}
sub schema { my $s = shift; return $s->_named_path( ['schemas'], @_ ) }

sub schema_column {
    my ( $self, $schema, $name, @config ) = @_;
    return $self->_named_path(
        [ 'schemas', _name( $schema, 'schema' ), 'columns' ],
        $name, @config );
}

sub schema_association {
    my ( $self, $schema, $name, @config ) = @_;
    return $self->_named_path(
        [ 'schemas', _name( $schema, 'schema' ), 'associations' ],
        $name, @config );
}

sub derived_table { my $s = shift; return $s->_named_path( ['schemas'], @_ ) }

# Filters, defaults, hiding, paths
sub default_selected {
    my ( $s, @v ) = @_;
    $s->{fragment}{default_selected} = [ map { _copy($_) } @v ];
    return $s;
}

sub required_selected {
    my ( $s, @v ) = @_;
    $s->{fragment}{required_selected} = [ map { _copy($_) } @v ];
    return $s;
}

sub required_order_by {
    my ( $s, @v ) = @_;
    $s->{fragment}{required_order_by} = [ map { _copy($_) } @v ];
    return $s;
}

sub required_group_by {
    my ( $s, @v ) = @_;
    $s->{fragment}{required_group_by} = [ map { _copy($_) } @v ];
    return $s;
}

sub required_filters {
    my ( $s, @v ) = @_;
    return $s->_append_list( ['required_filters'], @v );
}

sub hidden_paths {
    my ( $s, @v ) = @_;
    return $s->_append_list( ['hidden_paths'], @v );
}

sub database_extensions {
    my ( $s, @v ) = @_;
    return $s->_append_list( ['database_extensions'], @v );
}

sub path_alias {
    my ( $self, $name, $path ) = @_;
    $self->_hash_path( ['path_aliases'] )->{ _name( $name, 'path alias' ) } =
      "$path";
    return $self;
}

# Writes, rules, actions, capabilities
sub writes {
    my ( $self, @config ) = @_;
    my $cfg = _config( 'writes', @config );
    my $dst = $self->_hash_path( ['writes'] );
    $dst->{$_} = $cfg->{$_} for keys %$cfg;
    return $self;
}

sub write_op { my $s = shift; return $s->_named_path( ['writes'], @_ ) }

sub column_rule {
    my ( $self, $col, @config ) = @_;
    return $self->_append_list(
        [ 'source', 'columns', _name( $col, 'column' ), 'rules' ],
        _config( 'rule', @config ) );
}

sub normalize_column {
    my ( $self, $col, @steps ) = @_;
    return $self->_append_list(
        [ 'source', 'columns', _name( $col, 'column' ), 'normalize' ], @steps );
}

sub action     { my $s = shift; return $s->_named_path( ['actions'],      @_ ) }
sub capability { my $s = shift; return $s->_named_path( ['capabilities'], @_ ) }
sub filter     { my $s = shift; return $s->_named_path( ['filters'],      @_ ) }
sub function   { my $s = shift; return $s->_named_path( ['functions'],    @_ ) }

sub ratio_measure {
    my $s = shift;
    return $s->_named_path( ['ratio_measures'], @_ );
}

sub imports {
    my ( $s, @c ) = @_;
    $s->{fragment}{imports} = _config( 'imports', @c );
    return $s;
}
sub event { my $s = shift; return $s->_named_path( ['events'], @_ ) }

sub published_view {
    my $s = shift;
    return $s->_named_path( ['published_views'], @_ );
}

sub json_schema {
    my $s = shift;
    return $s->_named_path( ['json_schemas'], @_ );
}

sub pagination {
    my ( $s, @c ) = @_;
    $s->{fragment}{pagination} = _config( 'pagination', @c );
    return $s;
}

sub retarget {
    my ( $s, @c ) = @_;
    $s->{fragment}{retarget} = _config( 'retarget', @c );
    return $s;
}

# Query library
sub query_segment {
    my $s = shift;
    return $s->_named_path( [ 'query_library', 'segments' ], @_ );
}

sub query_projection {
    my $s = shift;
    return $s->_named_path( [ 'query_library', 'projections' ], @_ );
}

sub query_ordering {
    my $s = shift;
    return $s->_named_path( [ 'query_library', 'orderings' ], @_ );
}

sub query_view {
    my $s = shift;
    return $s->_named_path( [ 'query_library', 'views' ], @_ );
}

# Extensions & annotations (including annotations.explorer)
sub extension {
    my ( $self, $name, @config ) = @_;
    return $self->_named_path( ['extensions'], $name, @config );
}

sub annotation {
    my ( $self, $name, $value ) = @_;
    $self->_hash_path( ['annotations'] )->{ _name( $name, 'annotation' ) } =
      _copy($value);
    return $self;
}

sub explorer_editor {
    my ( $self, $name, @config ) = @_;
    return $self->_named_path( [ 'annotations', 'explorer', 'editors' ],
        $name, @config );
}

sub explorer_detail_action {
    my ( $self, $name, @config ) = @_;
    return $self->_named_path( [ 'annotations', 'explorer', 'detail_actions' ],
        $name, @config );
}

sub explorer_component {
    my ( $self, $name, $value ) = @_;
    $self->_hash_path( [ 'annotations', 'explorer', 'components' ] )
      ->{ _name( $name, 'component' ) } = _copy($value);
    return $self;
}

1;
