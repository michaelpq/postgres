
# Copyright (c) 2026, PostgreSQL Global Development Group

# Test replay on a standby restarting from a restartpoint, with a database
# directory already removed by the replay of a later record.

use strict;
use warnings FATAL => 'all';
use File::Path qw(rmtree);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf', 'allow_in_place_tablespaces = on');
$primary->start;
$primary->backup('backup');

my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'backup', has_streaming => 1);
$standby->append_conf('postgresql.conf', 'checkpoint_timeout = 1h');
$standby->start;

# Create a database with a table, returning its OID.
sub create_db
{
	my ($db, $options) = @_;

	$primary->safe_psql('postgres', "CREATE DATABASE $db $options");
	$primary->safe_psql($db,
		'CREATE TABLE tab AS SELECT generate_series(1, 1000)');
	return $primary->safe_psql('postgres',
		"SELECT oid FROM pg_database WHERE datname = '$db'");
}

# Rebuild a mapped index in a transaction left open.  The relation map
# update is logged at commit.
sub reindex_begin
{
	my $session = $primary->background_psql(shift);

	$session->query_safe('BEGIN');
	$session->query_safe('REINDEX INDEX pg_class_oid_index');
	return $session;
}

sub restartpoint
{
	$primary->safe_psql('postgres', 'CHECKPOINT');
	$primary->wait_for_replay_catchup($standby);
	$standby->safe_psql('postgres', 'CHECKPOINT');
}

# Log a relation map update after a restartpoint.
sub relmap_update
{
	my $session = reindex_begin(shift);

	restartpoint();
	$session->query_safe('COMMIT');
	$session->quit;
}

# The insert LSN is used, as ALTER DATABASE SET TABLESPACE does not flush
# the record removing the old directory.
sub crash_restart
{
	$primary->wait_for_catchup($standby, 'replay', $primary->lsn('insert'));
	$standby->stop('immediate');
	$standby->start;
}

sub count_rows
{
	my $stdout = '';

	$standby->psql(shift, 'SELECT count(*) FROM tab', stdout => \$stdout);
	return $stdout;
}

# Relation map update, database kept.
create_db('regression_keep', '');
relmap_update('regression_keep');
crash_restart();
is(count_rows('regression_keep'), '1000', 'database kept');

# Relation map update, database dropped.
my $oid = create_db('regression_drop', '');
relmap_update('regression_drop');
$primary->safe_psql('postgres', 'DROP DATABASE regression_drop');
crash_restart();
ok(!-d $standby->data_dir . "/base/$oid", 'database dropped');

# Relation map update, database and tablespace dropped.
$primary->safe_psql('postgres', "CREATE TABLESPACE regress_ts LOCATION ''");
create_db('regression_drop_ts', 'TABLESPACE regress_ts');
relmap_update('regression_drop_ts');
$primary->safe_psql('postgres', 'DROP DATABASE regression_drop_ts');
$primary->safe_psql('postgres', 'DROP TABLESPACE regress_ts');
crash_restart();
is( $standby->safe_psql(
		'postgres', "SELECT count(*) FROM pg_ls_dir('pg_tblspc')"),
	'0',
	'database and tablespace dropped');

# Database moved, removing its old directory.  A relation map update or a
# table creation re-creates the old directory before the copy is replayed.
$primary->safe_psql('postgres',
	"CREATE TABLESPACE regress_ts_move LOCATION ''");
foreach my $case ('plain', 'relmap', 'table')
{
	my $db = "regression_move_$case";

	create_db($db, '');
	$case eq 'relmap' ? relmap_update($db) : restartpoint();
	$primary->safe_psql($db, 'CREATE TABLE tab2 AS SELECT 1')
	  if $case eq 'table';
	$primary->safe_psql('postgres',
		"ALTER DATABASE $db SET TABLESPACE regress_ts_move");
	crash_restart();
	is(count_rows($db), '1000', "database moved, $case");
}

# Database copied, template dropped.
create_db('regression_template', '');
restartpoint();
$primary->safe_psql('postgres',
	'CREATE DATABASE regression_copy TEMPLATE regression_template STRATEGY FILE_COPY'
);
$primary->safe_psql('postgres', 'DROP DATABASE regression_template');
crash_restart();
is(count_rows('regression_copy'), '1000', 'template dropped');

# Relation map update with a directory missing once consistency is reached.
# Replay fails without re-creating the directory, also after a restart.
$oid = create_db('regression_missing', '');
my $session = reindex_begin('regression_missing');
$primary->safe_psql('postgres', 'CHECKPOINT');
$primary->wait_for_replay_catchup($standby);
$standby->stop;
my $dbdir = $standby->data_dir . "/base/$oid";
rmtree($dbdir);
$standby->start;

my $offset = -s $standby->logfile;
my $failure = qr/FATAL: .*could not stat directory "base\/$oid"/;
$session->query_safe('COMMIT');
$session->quit;
$standby->wait_for_log($failure, $offset);
$standby->stop('immediate', fail_ok => 1);

$offset = -s $standby->logfile;
ok(!$standby->start(fail_ok => 1), 'missing directory: restart fails');
ok($standby->log_contains($failure, $offset),
	'missing directory: same failure');
ok(!-d $dbdir, 'missing directory: not re-created');

done_testing();
