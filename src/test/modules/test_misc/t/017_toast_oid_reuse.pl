# Copyright (c) 2026, PostgreSQL Global Development Group

# A new TOAST value must not reuse the ID of a deleted value whose chunks
# are still in the heap, even if their index entries are marked LP_DEAD.

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('main');
$node->init;
$node->append_conf('postgresql.conf', 'autovacuum = off');
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION pageinspect');

# STORAGE EXTERNAL stores the value uncompressed in the TOAST table.
my $toastrel = $node->safe_psql(
	'postgres', q{
CREATE TABLE toast_reuse (v text);
ALTER TABLE toast_reuse ALTER COLUMN v SET STORAGE EXTERNAL;
INSERT INTO toast_reuse VALUES (repeat('a', 3000));
SELECT reltoastrelid::regclass FROM pg_class WHERE relname = 'toast_reuse';
});
my $valueid =
  $node->safe_psql('postgres', "SELECT DISTINCT chunk_id FROM $toastrel");

$node->safe_psql('postgres', 'DELETE FROM toast_reuse');

# Flush the index page, so that it is not being written out while the scan
# below sets its LP_DEAD marks.
$node->safe_psql('postgres', 'CHECKPOINT');

# Mark the index entries of the deleted chunks LP_DEAD.  The heap page has
# too much free space to be pruned, so the chunks stay in the heap.
$node->safe_psql(
	'postgres', qq{
SET enable_seqscan = off;
SET enable_bitmapscan = off;
SELECT count(*) FROM $toastrel WHERE chunk_id = '$valueid';
});
is( $node->safe_psql(
		'postgres',
		"SELECT count(*) > 0 AND bool_and(dead) FROM bt_page_items('${toastrel}_index', 1)"
	),
	't',
	'index entries of the deleted value are marked LP_DEAD');

# Make the deleted value's ID the next OID to be assigned.
$node->stop;
command_ok([ 'pg_resetwal', '--next-oid' => $valueid, $node->data_dir ],
	'set next OID to the deleted value ID');
$node->start;

$node->safe_psql('postgres',
	"INSERT INTO toast_reuse VALUES (repeat('b', 3000))");
isnt($node->safe_psql('postgres', "SELECT DISTINCT chunk_id FROM $toastrel"),
	$valueid, 'new TOAST value does not reuse the deleted value ID');

done_testing();
