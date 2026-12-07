
# Copyright (c) 2026, PostgreSQL Global Development Group

# Check that the minimum recovery point of a standby covers the WAL records
# whose effects impact some cluster files, before these files reach disk:
# - two-phase state files in a restart point.
# - relation map files written when replaying their WAL record.

use strict;
use warnings FATAL => 'all';
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

if ($ENV{enable_injection_points} ne 'yes')
{
	plan skip_all => 'Injection points not supported by this build';
}

my $node_primary = PostgreSQL::Test::Cluster->new('primary');
$node_primary->init(allows_streaming => 1);
$node_primary->append_conf('postgresql.conf',
	'max_prepared_transactions = 10');
$node_primary->start;

if (!$node_primary->check_extension('injection_points'))
{
	plan skip_all => 'Extension injection_points not installed';
}

$node_primary->safe_psql('postgres', 'CREATE EXTENSION injection_points;');
$node_primary->safe_psql('postgres',
	'CREATE TABLE test_tab (a int); INSERT INTO test_tab VALUES (0);');
$node_primary->safe_psql('postgres', 'CREATE DATABASE relmapdb;');

$node_primary->backup('backup');
my $node_standby = PostgreSQL::Test::Cluster->new('standby');
$node_standby->init_from_backup($node_primary, 'backup', has_streaming => 1);
# Prevent buffer writes from updating the minimum recovery, to improve the
# test stability.
$node_standby->append_conf(
	'postgresql.conf', q[
bgwriter_lru_maxpages = 0
shared_buffers = 32MB
]);
$node_standby->start;

# Two-phase state file written by a restart point.

my $psql_primary = $node_primary->background_psql('postgres');
$psql_primary->query_safe('BEGIN; UPDATE test_tab SET a = 1;');

$node_primary->safe_psql('postgres', 'CHECKPOINT;');
$node_primary->wait_for_replay_catchup($node_standby);
$node_standby->safe_psql('postgres', 'CHECKPOINT;');

$psql_primary->query_safe("PREPARE TRANSACTION 'test_prepared';");
$psql_primary->quit;
$node_primary->safe_psql('postgres', 'CHECKPOINT;');
$node_primary->wait_for_replay_catchup($node_standby);

$node_standby->safe_psql('postgres',
	"SELECT injection_points_attach('create-restart-point', 'wait');");
my $psql_standby =
  $node_standby->background_psql('postgres', on_error_stop => 0);
$psql_standby->query_until(
	qr/starting_checkpoint/, q(
   \echo starting_checkpoint
   CHECKPOINT;
));
$node_standby->wait_for_event('checkpointer', 'create-restart-point');

# Stop the standby without completing the restart point, then restart it.
$node_standby->stop('immediate');
$psql_standby->{run}->finish;
$node_standby->start;

$node_primary->safe_psql('postgres', "COMMIT PREPARED 'test_prepared';");
$node_primary->wait_for_replay_catchup($node_standby);
is($node_standby->safe_psql('postgres', 'SELECT a FROM test_tab;'),
	'1', 'standby restarted and replayed COMMIT PREPARED');

# Relation map file written when replaying its WAL record.
#
# VACUUM FULL on a mapped catalog writes a new relation map file when its
# WAL record is replayed.

$node_standby->safe_psql('postgres',
	"SELECT injection_points_attach('relmap-redo-after-write', 'wait');");

my $start_lsn = $node_primary->safe_psql('postgres',
	'SELECT pg_current_wal_insert_lsn();');
$node_primary->safe_psql('relmapdb', 'VACUUM FULL pg_class;');
$node_standby->wait_for_event('startup', 'relmap-redo-after-write');

# The new map file is on disk.  The minimum recovery point should be
# past the relation map record.
my ($stdout, $stderr) =
  run_command([ 'pg_controldata', $node_standby->data_dir ]);
$stdout =~ /^Minimum recovery ending location:\s+(\S+)$/m
  or die "could not find minimum recovery point";
my $min_recovery_point = $1;
is( $node_primary->safe_psql(
		'postgres',
		"SELECT '$min_recovery_point'::pg_lsn > '$start_lsn'::pg_lsn;"),
	't',
	'minimum recovery point covers relation map record');

# Crash the standby while the new map file is on disk, before the commit
# record of VACUUM FULL is replayed.
my ($waldump) = run_command(
	[
		'pg_waldump',
		'--path' => $node_primary->data_dir . '/pg_wal',
		'--start' => $start_lsn,
		'--rmgr' => 'RelMap',
	]);
$waldump =~ /lsn: ([0-9A-F]+\/[0-9A-F]+),/
  or die "could not find relation map record";
my $relmap_lsn = $1;

# Stop before the record is replayed, this should fail as the minimum
# recovery point is not reached yet.
$node_standby->stop('immediate');
$node_standby->append_conf(
	'postgresql.conf', qq[
recovery_target_lsn = '$relmap_lsn'
recovery_target_inclusive = off
recovery_target_action = 'pause'
]);
my $logstart = -s $node_standby->logfile;
is($node_standby->start(fail_ok => 1),
	0, 'standby rejects recovery target before relation map record');
ok( $node_standby->log_contains(
		'requested recovery stop point is before consistent recovery point',
		$logstart),
	'recovery target before relation map record is reported');

# Restart without the recovery target, then check that the catalogs of
# relmapdb can be read.
$node_standby->stop;
$node_standby->adjust_conf('postgresql.conf', 'recovery_target_lsn', undef);
$node_standby->adjust_conf('postgresql.conf', 'recovery_target_inclusive',
	undef);
$node_standby->adjust_conf('postgresql.conf', 'recovery_target_action',
	undef);
$node_standby->start;
$node_primary->wait_for_replay_catchup($node_standby);
is( $node_standby->safe_psql('relmapdb', 'SELECT count(*) > 0 FROM pg_class;'),
	't',
	'catalogs of relmapdb readable after restart');

done_testing();
