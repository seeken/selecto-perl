package Selecto::PostgreSQL::RuleCandidates;
use 5.034;
use strict;
use warnings;
use Selecto::Error        ();
use JSON::PP              ();
use Selecto::Identifier   ();
use Hash::Util::FieldHash qw(fieldhash);

# The storage a types hash was granted by a check that asked to keep it
# (_reuse_checked), by that hash (an entry goes when the hash does). Only
# Selecto::WriteRules asks: a row's types come from its own storage check
# (_check_storage) and are projected once, later in the same admission and
# transaction, so the table lock and the safety answer that check took still
# hold and the projection uses them instead of asking again. An entry is
# used at most once: the projection that asks for it removes it, and a new
# check of the same hash removes it first, so a failed re-check leaves none.
# Neither the check nor the projection keeps or reuses an entry unless asked,
# so the adapter's methods called directly lock and check every time.
fieldhash my %CHECKED;

sub _pending {
    Selecto::Error->throw( 'required_data_rule_pending',
        'PostgreSQL rules require protected ordinary scalar storage' );
}

# Runs statements of the check. The database's own refusal (a lock it cannot
# give in time, a cancelled statement) is an error of the library, typed as
# for every other statement.
sub _answered {
    my ( $adapter, $run ) = @_;
    my $result;
    return $result if eval { $result = $run->(); 1 };
    die $adapter->normalize_error($@);
}

# Conservative protection also covers membership phantoms and writers that do
# not follow the parent-lock protocol. Locks live until the owning transaction
# ends. READ COMMITTED gives a waiter a fresh candidate after its predecessor.
sub lock_relation {
    my ( $class, $adapter, $relation ) = @_;
    return unless $adapter->_transaction_open;
    my $table = $adapter->_sql_name( Selecto::Identifier::checked($relation) );
    my $dbh   = $adapter->dbh;
    _answered(
        $adapter,
        sub {
            defined( $dbh->do("LOCK TABLE $table IN SHARE ROW EXCLUSIVE MODE") )
              or die Selecto::SQL::_dbi_error( $dbh,
                'the table could not be locked' );
        }
    );
    return $table;
}

# insert_only => 1 says that the whole transaction unit being admitted only
# inserts new rows (Selecto::WriteRules::_insert_only_graph). PostgreSQL runs
# a referential action (CASCADE, SET NULL, SET DEFAULT) only for a DELETE or
# a key UPDATE of the referenced table, so such a unit cannot fire one and an
# incoming foreign key's action is not a reason to refuse. Every other
# condition stays: triggers, rewrite rules, generated columns and inheritance
# act on an INSERT too.
#
# rechecked => 1 says that the caller writes one row of this table and checks
# what its rules read again after the write, in the same transaction
# (Selecto::WriteRules::recheck_delta_root). An ordinary trigger may then
# fire; a deferrable one could still run after that check and stays refused.
# An UPDATE fires an incoming key's action only when it changes a referenced
# column, so only an ON UPDATE action on an assigned column is refused.
sub storage {
    my ( $class, $adapter, $command, $types, %options ) = @_;
    delete $CHECKED{$types} if ref($types) eq 'HASH';
    _pending() unless $adapter->_transaction_open;
    my $table   = $class->lock_relation( $adapter, $command->relation );
    my $dbh     = $adapter->dbh;
    my $actions = $options{insert_only} ? '' : q{
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint f WHERE f.confrelid=c.oid AND f.contype='f' AND (f.confupdtype NOT IN ('a','r') OR f.confdeltype NOT IN ('a','r')))};
    my $triggers = '';
    my @assigned;

    if ( $options{rechecked} && $command->operation eq 'update' ) {
        $triggers = ' AND t.tgdeferrable';
        @assigned = sort keys %{ $command->assignments };
        my $marks = join ', ', ('CAST(? AS pg_catalog.text)') x @assigned;
        $actions = !@assigned ? '' : qq{
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint f
            JOIN pg_catalog.pg_attribute k ON k.attrelid=f.confrelid AND k.attnum=ANY(f.confkey)
            WHERE f.confrelid=c.oid AND f.contype='f' AND f.confupdtype NOT IN ('a','r')
              AND CAST(k.attname AS pg_catalog.text) IN ($marks))};
    }
    my $check = qq{
        SELECT c.relkind = 'r'
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_inherits i WHERE i.inhrelid=c.oid OR i.inhparent=c.oid)
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t WHERE t.tgrelid=c.oid AND NOT t.tgisinternal$triggers)
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_rewrite r WHERE r.ev_class=c.oid)
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped AND a.attgenerated<>'')$actions
        FROM pg_catalog.pg_class c WHERE c.oid=pg_catalog.to_regclass(CAST(? AS pg_catalog.text))
    };
    my $safe = _answered(
        $adapter,
        sub {
            my ($answer) =
              $dbh->selectrow_array( $check, undef, @assigned, $table );
            die Selecto::SQL::_dbi_error( $dbh,
                'the storage could not be read' )
              if $dbh->err;
            return $answer;
        }
    );
    _pending() unless $safe;
    my $storage = _answered( $adapter,
        sub { $adapter->insert_admission_storage( $command, $types ) } );
    $CHECKED{$types} = {
        adapter     => $adapter,
        relation    => $command->relation,
        storage     => $storage,
        insert_only => $options{insert_only} ? 1 : 0
      }
      if $options{_reuse_checked} && ref($types) eq 'HASH';
    return $storage;
}

# $types are the declared types the caller's storage check took for this
# row (Selecto::WriteRules::_check_storage). They are passed in, never kept
# per relation: two rows of one graph can share a table (a tree) and check
# different fields, and each row's rules must see its own fields as stored.
sub project {
    my ( $class, $adapter, $command, $values, $types, %options ) = @_;
    Selecto::Error->throw( 'required_data_rule_pending',
        'rule projection requires the row\'s checked storage types' )
      unless ref($types) eq 'HASH';
    my $checked = $options{_reuse_checked} ? delete $CHECKED{$types} : undef;
    my $storage =
         $checked
      && $checked->{adapter} == $adapter
      && $checked->{relation} eq $command->relation
      && ( !$checked->{insert_only} || $options{insert_only} )
      && $adapter->_transaction_open
      ? $checked->{storage}
      : $class->storage( $adapter, $command, $types, %options,
        _reuse_checked => 0 );
    my %projected = %$values;
    my @casts     = grep {
             exists $values->{$_}
          && defined $values->{$_}
          && !( ref( $values->{$_} ) && !JSON::PP::is_bool( $values->{$_} ) )
    } sort keys %$storage;
    return \%projected unless @casts;

    # A value its column cannot hold (out of range, not a date) fails its
    # cast. That is the database's own answer to the write, typed as the
    # write's would be (query_error with its SQLSTATE); the savepoint keeps
    # the caller's transaction usable.
    my $savepoint = Selecto::SQL::_savepoint_name('selecto_rule_projection');
    $adapter->_savepoint_command( create => $savepoint );
    my $ok = eval {

        # One statement for the whole row.
        my @row = $adapter->dbh->selectrow_array(
            'SELECT '
              . join( ', ', map { "CAST(? AS $storage->{$_}{cast})" } @casts ),
            undef,
            map {
                JSON::PP::is_bool( $values->{$_} )
                  ? ( $values->{$_} ? 1 : 0 )
                  : $values->{$_}
            } @casts
        );
        for my $i ( 0 .. $#casts ) {
            my $field = $casts[$i];
            $projected{$field} =
              $types->{$field} eq 'boolean'
              ? ( $row[$i] ? JSON::PP::true : JSON::PP::false )
              : $row[$i];
        }
        1;
    };
    my $error = $ok ? undef : $adapter->normalize_error($@);
    $adapter->_savepoint_command( $ok ? 'release' : 'rollback', $savepoint );
    $adapter->_savepoint_command( release => $savepoint ) unless $ok;
    die $error                                            unless $ok;
    return \%projected;
}

1;
