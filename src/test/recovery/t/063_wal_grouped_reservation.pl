# Copyright (c) 2026, PostgreSQL Global Development Group

# Grouped WAL reservation: backends that reserve WAL space at the same time
# join a group, and the group's leader reserves the whole group with one
# update of the insert position.  This test pauses backends in the narrow
# windows of that protocol and checks that every record lands where it
# should: every paused insertion completes, pg_waldump reads every record
# with a correct prev-link, and amcheck finds the indexes consistent.
use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

# Notes on how this test pauses backends:
# - The injection points run inside the critical section that every WAL
#   insertion is in, where nothing may be loaded or allocated.  So each
#   session that waits on one loads it into its cache first, with
#   injection_points_load().  A loaded point stays in that session's cache,
#   so a paused session writes exactly one record: a non-transactional
#   logical message, which has no commit record.
# - While a group's leader is paused, any backend that writes WAL joins its
#   group and waits too.  That includes a new connection setting hint bits
#   on catalog pages.  So the test vacuums first, opens every session before
#   any pause, and polls and wakes only from one monitor session whose
#   queries have already run once.

plan skip_all => 'Injection points not supported by this build'
  unless $ENV{enable_injection_points} eq 'yes';

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# One join slot, so that every inserter joins the same group.
$node->append_conf(
	'postgresql.conf', q[
wal_grouped_reservation = on
wal_group_join_slots = 1
wal_group_direct_first = off
autovacuum = off
checkpoint_timeout = 1h
max_wal_size = 4GB
wal_keep_size = 4GB
]);
$node->start;

if (!$node->check_extension('injection_points'))
{
	plan skip_all => 'Extension injection_points not installed';
}

$node->safe_psql('postgres', q(CREATE EXTENSION injection_points));
$node->safe_psql('postgres', q(CREATE EXTENSION amcheck));
$node->safe_psql('postgres', 'VACUUM');
my $start_lsn =
  $node->safe_psql('postgres', 'SELECT pg_current_wal_insert_lsn()');

my $monitor = $node->background_psql('postgres');
$monitor->query_safe(
	q(SELECT wait_event, state FROM pg_stat_activity WHERE pid = pg_backend_pid()));
$monitor->query_safe(q(SELECT 'injection_points_wakeup'::regproc));

# A session that will write one 'grp' logical message, with its catalog
# lookups already done.
sub new_session
{
	my $s = $node->background_psql('postgres');
	$s->query_safe(q(SELECT pg_logical_emit_message(false, 'warm', 'x')));
	return ($s, $s->query_safe('SELECT pg_backend_pid()'));
}

# Make the session wait at the given point the next time it reaches it.
sub pause_at
{
	my ($s, $point) = @_;
	$s->query_safe(
		qq(SELECT injection_points_set_local();
		   SELECT injection_points_attach('$point', 'wait');
		   SELECT injection_points_load('$point')));
}

sub emit
{
	my ($s, $who) = @_;
	$s->query_until(
		qr/started/, qq(\\echo started
SELECT pg_logical_emit_message(false, 'grp', '$who');
));
}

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

# Wait until the given backend has finished its statement.
sub wait_idle
{
	my ($pid, $what) = @_;
	foreach my $i (0 .. 10 * $PostgreSQL::Test::Utils::timeout_default)
	{
		return if !still_active($pid);
		usleep(100_000);
	}
	die "$what did not complete";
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
my ($leader, $leader_pid) = new_session();
my ($member, $member_pid) = new_session();
my ($third, $third_pid) = new_session();
pause_at($leader, 'wal-group-leader-before-close');
pause_at($member, 'wal-group-member-before-entry');
pause_at($third, 'wal-group-member-after-entry');

# The leader joins an empty group and stops before closing it.
emit($leader, 'leader');
wait_for_point($leader_pid, 'wal-group-leader-before-close');

# The member joins the same group as member 1 and stops before its entry.
emit($member, 'member');
wait_for_point($member_pid, 'wal-group-member-before-entry');

# A third backend joins as member 2 and publishes its entry at once.  It
# stops just after publishing, so we know entry 2 is there before the
# leader closes the group.
emit($third, 'third');
wait_for_point($third_pid, 'wal-group-member-after-entry');

# Let the leader close the group.  It has entry 2 but not entry 1, so it
# must keep waiting, and so must everyone in the group.
wakeup('wal-group-leader-before-close');
usleep(500_000);
ok(still_active($leader_pid),
	'leader waits for the entry of a member that has joined but not published');
ok(still_active($third_pid), 'the rest of the group waits with it');

# Now let the member publish, and let the third backend go on.  The whole
# group completes.
wakeup('wal-group-member-before-entry');
wakeup('wal-group-member-after-entry');
wait_idle($leader_pid, 'the leader');
wait_idle($member_pid, 'the late member');
wait_idle($third_pid, 'the third member');
pass('a group with a late entry completes');

########
# A leader pauses while its join slot is CLOSED.  Other inserters must not
# join that group; they wait for the slot to reopen and join a new one.
########
my ($closer, $closer_pid) = new_session();
my ($late, $late_pid) = new_session();
pause_at($closer, 'wal-group-leader-after-close');
pause_at($late, 'wal-group-join-closed');
emit($closer, 'closer');
wait_for_point($closer_pid, 'wal-group-leader-after-close');

# The late inserter finds the only join slot closed, and stops there.
emit($late, 'late');
wait_for_point($late_pid, 'wal-group-join-closed');
pass('an inserter does not join a group whose slot is closed');

# Once the leader has reopened the slot, the late inserter joins a new group.
wakeup('wal-group-leader-after-close');
wait_idle($closer_pid, 'the leader of the closed group');
wakeup('wal-group-join-closed');
wait_idle($late_pid, 'the inserter that found the slot closed');
pass('inserters join a new group once the slot reopens');

$_->quit for ($leader, $member, $third, $closer, $late);
$monitor->quit;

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
			"063_insert_$nslots" =>
			  q(INSERT INTO u (c, pad) VALUES (:client_id, repeat('x', 1 + :client_id % 50));)
		});
}

########
# Every record must read back with a correct prev-link, all five paused
# messages must be there, and the indexes must match the heap.
########
my $end_lsn =
  $node->safe_psql('postgres', 'SELECT pg_current_wal_flush_lsn()');
my ($stdout, $stderr);
IPC::Run::run [
	'pg_waldump',
	'--path' => $node->data_dir . '/pg_wal',
	'--start' => $start_lsn,
	'--end' => $end_lsn,
  ],
  '>' => \$stdout,
  '2>' => \$stderr;
is($stderr, '', 'pg_waldump reads every record written with grouped reservation')
  or diag("pg_waldump: $stderr");
my $grp = () = $stdout =~ /prefix "grp"/g;
is($grp, 5, 'all five paused messages are in the WAL');

is( $node->safe_psql(
		'postgres',
		q(SELECT count(*) > 0 FROM (SELECT bt_index_check(c.oid, true)
		    FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
		    JOIN pg_am a ON a.oid = c.relam
		   WHERE a.amname = 'btree' AND c.relpersistence = 'p') s)),
	't',
	'amcheck passes on every btree index');

# And after a crash, recovery replays it all.
my $rows = $node->safe_psql('postgres', 'SELECT count(*) FROM u');
$node->stop('immediate');
$node->start;
is($node->safe_psql('postgres', 'SELECT count(*) FROM u'),
	$rows, 'concurrent inserts survive crash recovery');

done_testing();
