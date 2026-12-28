use 5.034;
use strict;
use warnings;
use Test::More;
use Storable qw(dclone);
use DBI;
use Selecto::Domain;
use Selecto::Engine;
use Selecto::SQLite;
use Selecto::RatioMeasures;
my $c={
    schema_version => 3,
    name => 'Orders',
    source => {
        source_table => 'orders',
        rows => 'shared',
        primary_key => 'id',
        field_order => [qw(id mode quoted_amount piece_count)],
        columns => {
            id => {
                type => 'integer',
            },
            mode => {
                type => 'string',
            },
            quoted_amount => {
                type => 'decimal',
                unit => {kind=>'currency',code=>'USD'},
            },
            piece_count => {
                type => 'integer',
                unit => {kind=>'count'},
            },
        },
    },
};
my $before=Selecto::Domain->parse($c,strict=>1)->fingerprint;
$c->{ratio_measures}{amount_per_piece}={label=>'Amount per piece',numerator=>{field=>'quoted_amount',function=>'sum'},denominator=>{field=>'piece_count',function=>'sum'}};
my $d=Selecto::Domain->parse($c,strict=>1);
isnt $d->fingerprint,$before,'ratio declaration affects fingerprint';
is_deeply(Selecto::RatioMeasures->definitions($d)->{amount_per_piece}{unit},{kind=>'ratio',numerator=>{kind=>'currency',code=>'USD'},denominator=>{kind=>'count'}},'unit derived as numerator per denominator');
my $dbh=DBI->connect('dbi:SQLite:dbname=:memory:','','',{RaiseError=>1});
$dbh->do('CREATE TABLE orders(id INTEGER,mode TEXT,quoted_amount INTEGER,piece_count INTEGER)');
$dbh->do(q{INSERT INTO orders VALUES(1,'air',100,1),(2,'air',100,9),(3,'road',80,0)});
my $e=Selecto::Engine->new(domain=>$d,adapter=>Selecto::SQLite->new(dbh=>$dbh));
my $x=Selecto::RatioMeasures->expression(Selecto::RatioMeasures->definitions($d)->{amount_per_piece});
is_deeply $e->all($e->query->select('mode',$x->as('amount_per_piece'))->group_by(['mode'])->order_by('mode'))->{rows},[['air',20],['road',undef]],'ratio of sums and NULL zero denominator';
for my $bad (['numerator','function','avg'],['numerator','field','mode'],['denominator','field','missing']) {
 my $copy=dclone($c);$copy->{ratio_measures}{amount_per_piece}{$bad->[0]}{$bad->[1]}=$bad->[2];
 ok !eval{Selecto::Domain->parse($copy,strict=>1);1},'invalid ratio operand refused';
}
# In Domain v3, ratio_measures may not reference hidden columns or hidden paths.
for my $mark (qw(hidden related)) {
 my $copy=dclone($c);
 if ($mark eq 'related') {
  push @{$copy->{source}{field_order}},'site_id';
  $copy->{source}{columns}{site_id}={type=>'integer'};
  $copy->{source}{associations}{site}={to=>'sites',on=>{site_id=>'id'},join=>'left',cardinality=>'one'};
  $copy->{schemas}{sites}={
      source_table => 'sites',
      rows => 'shared',
      primary_key => 'id',
      field_order => [qw(id fee)],
      columns => {
          id => { type => 'integer' },
          fee => { type => 'integer' },
      },
  };
  $copy->{hidden_paths}=['site.fee'];
  $copy->{ratio_measures}{amount_per_piece}{numerator}{field}='site.fee';
 }
 else { $copy->{source}{columns}{quoted_amount}{hidden}=JSON::PP::true }
 my $ok=eval{Selecto::Domain->parse($copy,strict=>1);1};
 my $err=$@;
 ok !$ok && $err && $err->details->{reason} eq 'hidden_field_used',"ratio_measures over $mark operand is refused at load time";
}
done_testing;
