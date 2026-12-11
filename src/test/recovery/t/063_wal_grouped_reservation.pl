# Copyright (c) 2026, PostgreSQL Global Development Group

# Grouped WAL reservation: backends that reserve WAL space at the same time
# join a group, and the group's leader reserves the whole group with one
# update of the insert position.  This test pauses backends in the narrow
# windows of that protocol and checks that every record lands where it
# should: the inserts all commit, pg_waldump reads every record with a
# correct prev-link, and amcheck finds the indexes consistent.
use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

# The injection points run inside the critical section that every WAL
# insertion is in, where nothing may be loaded or allocated.  So each
# session that waits on one loads it into its cache first, with
# injection_points_load().

plan skip_all => 'Injection points not supported by this build'
  unless $ENV{enable_injection_points} eq 'yes';

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# One join slot, so that every inserter joins the same group.
$node->append_conf(
	'postgresql.conf', q[
wal_grouped_reservation = on
wal_group_join_slots = 1
autovacuum = off
checkpoint_timeout = 1h
]);
$node->start;

if (!$node->check_extension('injection_points'))
{
	plan skip_all => 'Extension injection_points not installed';
}

$node->safe_psql('postgres', q(CREATE EXTENSION injection_points));
$node->safe_psql('postgres', q(CREATE EXTENSION amcheck));
# One table per session: a backend paused inside WAL insertion holds the
# content lock of the heap page it is inserting into.
foreach my $tab (qw(t_leader t_member t_third t_closed t_late))
{
	$node->safe_psql('postgres',
		"CREATE TABLE $tab (i int PRIMARY KEY, who text NOT NULL)");
}
my $all_rows = q(SELECT (SELECT count(*) FROM t_leader) + (SELECT count(*) FROM t_member)
	+ (SELECT count(*) FROM t_third) + (SELECT count(*) FROM t_closed) + (SELECT count(*) FROM t_late));
my $start_lsn =
  $node->safe_psql('postgres', 'SELECT pg_current_wal_insert_lsn()');

# While a group's leader is paused, any backend that writes WAL joins its
# group and waits too.  That includes a new connection setting hint bits on
# catalog pages.  So vacuum first, open every session before any pause, and
# poll and wake only from one monitor session whose queries have run once.
$node->safe_psql('postgres', 'VACUUM');
my $monitor = $node->background_psql('postgres');
$monitor->query_safe(
	q(SELECT wait_event, state FROM pg_stat_activity WHERE pid = pg_backend_pid()));
$monitor->query_safe(q(SELECT 'injection_points_wakeup'::regproc));

# Wait until the given backend waits on the given injection point.
sub wait_for_point
{
	my ($pid, $point) = @_;
	foreach my $i (0 .. 10 * $PostgreSQL::Test::Utils::timeout_default)
	{
		return
		  if $monitor->query_safe(
			"SELECT wait_event = '$point' FROM pg_stat_activity WHERE pid = $pid"
		  ) eq 't';
		usleep(100_000);
	}
	die "backend $pid did not reach $point";
}

# True if the given backend is still running a statement.
sub still_active
{
	my ($pid) = @_;
	return $monitor->query_safe(
		"SELECT state = 'active' FROM pg_stat_activity WHERE pid = $pid") eq
	  't';
}

sub wakeup
{
	my ($point) = @_;
	$monitor->query_safe("SELECT injection_points_wakeup('$point')");
}

########
# A member pauses between joining and publishing its entry.  The leader
# must wait for that entry, not just for the last member's.
########
my $leader = $node->background_psql('postgres');
my $member = $node->background_psql('postgres');
my $third = $node->background_psql('postgres');
$third->query_safe(q(SELECT count(*) FROM t_third));
my $leader_pid = $leader->query_safe('SELECT pg_backend_pid()');
my $member_pid = $member->query_safe('SELECT pg_backend_pid()');

$leader->query_safe(
	q(SELECT injection_points_set_local();
	  SELECT injection_points_attach('wal-group-leader-before-close', 'wait');
	  SELECT injection_points_load('wal-group-leader-before-close')));
$member->query_safe(
	q(SELECT injection_points_set_local();
	  SELECT injection_points_attach('wal-group-member-before-entry', 'wait');
	  SELECT injection_points_load('wal-group-member-before-entry')));

# The leader joins an empty group and stops before closing it.
$leader->query_until(
	qr/started/, q(\echo started
INSERT INTO t_leader VALUES (1, 'leader');
));
wait_for_point($leader_pid, 'wal-group-leader-before-close');

# The member joins the same group as member 1 and stops before its entry.
$member->query_until(
	qr/started/, q(\echo started
INSERT INTO t_member VALUES (2, 'member');
));
wait_for_point($member_pid, 'wal-group-member-before-entry');

# A third backend joins as member 2 and publishes its entry at once.
$third->query_until(
	qr/started/, q(\echo started
INSERT INTO t_third VALUES (3, 'third');
));

# Let the leader close the group.  It has entry 2 but not entry 1, so it
# must keep waiting, and so must everyone in the group.
wakeup('wal-group-leader-before-close');
usleep(500_000);
ok(still_active($leader_pid),
	'leader waits for the entry of a member that has joined but not published');

# Now let the member publish.  The whole group completes.
wakeup('wal-group-member-before-entry');
$leader->quit;
$member->quit;
$third->quit;
$node->poll_query_until('postgres', "SELECT ($all_rows) = 3")
  or die 'the group did not complete';
pass('a group with a late entry completes');

########
# A leader pauses while its join slot is CLOSED.  Other inserters must not
# join that group; they wait for the slot to reopen and join a new one.
########
$leader = $node->background_psql('postgres');
$leader_pid = $leader->query_safe('SELECT pg_backend_pid()');
my $late = $node->background_psql('postgres');
my $late_pid = $late->query_safe('SELECT pg_backend_pid()');
$late->query_safe(q(SELECT count(*) FROM t_late));
$leader->query_safe(
	q(SELECT injection_points_set_local();
	  SELECT injection_points_attach('wal-group-leader-after-close', 'wait');
	  SELECT injection_points_load('wal-group-leader-after-close')));
$leader->query_until(
	qr/started/, q(\echo started
INSERT INTO t_closed VALUES (10, 'closed-leader');
));
wait_for_point($leader_pid, 'wal-group-leader-after-close');

$late->query_until(
	qr/started/, q(\echo started
INSERT INTO t_late VALUES (11, 'late');
));
usleep(500_000);
ok(still_active($late_pid),
	'an inserter does not join a group whose slot is closed');

wakeup('wal-group-leader-after-close');
$leader->quit;
$late->quit;
$node->poll_query_until('postgres', "SELECT ($all_rows) = 5")
  or die 'inserts after a closed slot did not complete';
pass('inserters join a new group once the slot reopens');

########
# Many inserters reusing the one join slot and their insertion slots fast,
# then the same with all 16 join slots.
########
$node->safe_psql('postgres',
	q(CREATE TABLE u (id bigserial PRIMARY KEY, c int, pad text)));
foreach my $nslots (1, 16)
{
	$node->safe_psql('postgres',
		"ALTER SYSTEM SET wal_group_join_slots = $nslots; SELECT pg_reload_conf()"
	);
	$node->pgbench(
		'--no-vacuum --client=32 --jobs=4 --time=5',
		0,
		[qr{processed: [1-9]}],
		[qr{^$}],
		"concurrent small inserts with $nslots join slots",
		{
			"063_insert" =>
			  q(INSERT INTO u (c, pad) VALUES (:client_id, repeat('x', 1 + :client_id % 50));)
		});
}

########
# Every record must read back with a correct prev-link, and the indexes
# must match the heap.
########
my $end_lsn =
  $node->safe_psql('postgres', 'SELECT pg_current_wal_flush_lsn()');
$node->safe_psql('postgres', 'CHECKPOINT');
command_ok(
	[
		'pg_waldump', '--quiet',
		'--path' => $node->data_dir . '/pg_wal',
		'--start' => $start_lsn,
		'--end' => $end_lsn,
	],
	'pg_waldump reads every record written with grouped reservation');

is( $node->safe_psql(
		'postgres',
		q(SELECT count(*) FROM (SELECT bt_index_check(c.oid, true)
		    FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
		    JOIN pg_am a ON a.oid = c.relam
		   WHERE a.amname = 'btree' AND c.relpersistence = 'p') s)) > 0,
	1,
	'amcheck passes on every btree index');

$monitor->quit;

# And after a crash, recovery replays it all.
$node->stop('immediate');
$node->start;
is($node->safe_psql('postgres', "SELECT $all_rows"),
	'5', 'all paused inserts survive crash recovery');
ok($node->safe_psql('postgres', 'SELECT count(*) FROM u') > 0,
	'concurrent inserts survive crash recovery');

done_testing();
