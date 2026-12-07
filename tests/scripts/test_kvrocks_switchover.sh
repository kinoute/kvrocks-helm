# image: kvrocks
# The handover: every way it can end, and what it leaves behind.

# kv-0 is master at offset 100, kv-1 and kv-2 hold every write, all Sentinels name kv-0, and a
# failover promotes kv-1.
cluster_ready() {
  kvrocks_master localhost 100
  kvrocks_replica kv-1.h kv-0.h 100
  kvrocks_replica kv-2.h kv-0.h 100
  for sentinel in localhost kv-1.h kv-2.h; do
    sentinel_names "$sentinel" kv-0.h 1
  done
  sentinel_replicas localhost "kv-1.h slave 300 100" "kv-2.h slave 300 100"
  reply localhost:6379 "client pause" "OK"
  reply localhost:6379 "client unpause" "OK"
  reply localhost:6379 "client kill" "2"
  reply localhost:6379 "config rewrite" "OK"
  promote_on_failover localhost kv-1.h 2
  step_down_on_slaveof
}

switchover() { # $@: arguments of the script. Sets STATUS; 124 if it hangs.
  STATUS=0
  timeout 30 /scripts/kvrocks-switchover.sh "$@" >"$WORLD/out" 2>&1 || STATUS=$?
}

test_a_handover_promotes_a_replica_and_steps_down() {
  cluster_ready
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:26379 sentinel failover kvrocks"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
  assert_called "localhost:6379 client kill type normal"
  first_pause=$(calls | grep -n 'client pause' | head -n 1 | cut -d: -f1)
  failover=$(calls | grep -n 'sentinel failover' | cut -d: -f1)
  [ "$first_pause" -lt "$failover" ] || fail "writes must be paused before the failover"
}

# HAProxy still routes clients to the former master for a few seconds after it steps down.
# Released, their writes would be refused as read-only; held, HAProxy closes their sessions
# before any of them runs.
test_writes_stay_paused_on_the_former_master_once_it_stepped_down() {
  cluster_ready
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_not_called "localhost:6379 client unpause"
  stepped_down=$(line_of "localhost:6379 slaveof")
  last_pause=$(calls | grep -n -F "localhost:6379 client pause" | tail -n 1 | cut -d: -f1)
  [ "$last_pause" -gt "$stepped_down" ] || fail "writes must be paused again once this pod is a replica"
  [ "$(cat "$WRITE_HOLDS_DIR/handover")" -gt "$(date +%s%3N)" ] ||
    fail "the handover must still hold the writes when it ends"
}

test_a_replica_has_nothing_to_hand_over() {
  cluster_ready
  kvrocks_replica localhost kv-1.h
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_not_called "localhost:6379 client pause"
}

test_a_kvrocks_that_does_not_answer_is_not_taken_for_a_replica() {
  cluster_ready
  down localhost:6379
  switchover --stopping
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
}

test_no_handover_when_no_sentinel_names_this_pod() {
  cluster_ready
  for sentinel in localhost kv-1.h kv-2.h; do
    sentinel_names "$sentinel" kv-1.h 2
  done
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "localhost:6379 client pause"
}

tilted() { # $1: Sentinel host, which then reports TILT mode
  reply "$1:26379" "info sentinel" "# Sentinel
sentinel_masters:1
sentinel_tilt:1
sentinel_tilt_since_seconds:3"
}

test_a_sentinel_in_tilt_mode_is_not_asked_for_the_failover() {
  cluster_ready
  tilted localhost
  sentinel_replicas kv-1.h "kv-1.h slave 300 100" "kv-2.h slave 300 100"
  promote_on_failover kv-1.h kv-1.h 2
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "kv-1.h:26379 sentinel failover kvrocks"
  assert_not_called "localhost:26379 sentinel failover"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
}

test_when_every_sentinel_is_in_tilt_mode_one_is_asked_all_the_same() {
  cluster_ready
  for sentinel in localhost kv-1.h kv-2.h; do
    tilted "$sentinel"
  done
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:26379 sentinel failover kvrocks"
  grep -q 'in TILT mode' "$WORLD/out" || fail "no word of TILT; output was:
$(cat "$WORLD/out")"
}

# kv-2 was master until a moment ago: the Sentinel of kv-1 read its INFO just before it
# stepped down, and reads it again on its third answer from now.
kv_1_sees_kv_2_as_master_until_its_third_answer() {
  handler kv-1.h:26379 "sentinel replicas kvrocks" <<'HANDLER'
answers=$(($(cat "$WORLD/answers" 2>/dev/null || echo 0) + 1))
echo "$answers" >"$WORLD/answers"
role=master
if [ "$answers" -ge 3 ]; then
  role=slave
fi
if [ "$answers" -eq 3 ]; then
  echo "kv-1.h:26379 now sees kv-2.h as a replica" >>"$WORLD/calls"
fi
printf 'name\nkv-1.h:6379\nip\nkv-1.h\nflags\nslave\nlast-ok-ping-reply\n300\nrole-reported\nslave\nslave-priority\n100\n'
printf 'name\nkv-2.h:6379\nip\nkv-2.h\nflags\nslave\nlast-ok-ping-reply\n300\nrole-reported\n%s\nslave-priority\n100\n' "$role"
HANDLER
}

# Promoted while a peer Sentinel still holds it for a master, kv-2 would be turned back into a
# replica by that peer, and the failover would wait out its timeout.
test_writes_are_paused_only_once_every_sentinel_sees_the_candidates_as_replicas() {
  cluster_ready
  kv_1_sees_kv_2_as_master_until_its_third_answer
  switchover
  assert_eq 0 "$STATUS" "exit status"
  seen=$(line_of "kv-1.h:26379 now sees kv-2.h as a replica")
  paused=$(line_of "localhost:6379 client pause")
  [ -n "$seen" ] && [ "$seen" -lt "$paused" ] ||
    fail "writes must be paused only once every Sentinel sees kv-2 as a replica; calls were:
$(calls | sed 's/^/      /')"
  grep -q 'the Sentinel on kv-1.h last saw kv-2.h report itself as master' "$WORLD/out" ||
    fail "no word of the wait; output was:
$(cat "$WORLD/out")"
}

test_a_sentinel_that_keeps_seeing_a_candidate_as_master_delays_the_handover_only_so_long() {
  cluster_ready
  sentinel_replicas kv-1.h "kv-1.h slave 300 100" "kv-2.h slave 300 100 master"
  export INFO_SEEN_TIMEOUT_SECONDS=1
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:26379 sentinel failover kvrocks"
  grep -q 'WARNING: a Sentinel still sees a replica as master' "$WORLD/out" ||
    fail "no warning; output was:
$(cat "$WORLD/out")"
}

# Sentinel promotes none but the candidates: a replica it cannot reach is not waited for.
test_a_replica_sentinel_cannot_promote_does_not_delay_the_handover() {
  cluster_ready
  sentinel_replicas localhost "kv-1.h slave 300 100" "kv-2.h slave,s_down 300 100"
  sentinel_replicas kv-1.h "kv-1.h slave 300 100" "kv-2.h slave,disconnected 300 100 master"
  export INFO_SEEN_TIMEOUT_SECONDS=1
  switchover
  assert_eq 0 "$STATUS" "exit status"
  if grep -q 'report itself as master' "$WORLD/out"; then
    fail "waited for a replica Sentinel cannot promote; output was:
$(cat "$WORLD/out")"
  fi
}

test_no_handover_on_a_kvrocks_that_cannot_pause_writes() {
  cluster_ready
  reply localhost:6379 "client pause" "ERR syntax error"
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
}

test_a_replica_behind_cancels_the_handover_and_writes_resume() {
  cluster_ready
  kvrocks_replica kv-2.h kv-0.h 50
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
  assert_called "localhost:6379 client unpause"
}

test_when_stopping_a_cancelled_handover_keeps_writes_paused() {
  cluster_ready
  kvrocks_replica kv-2.h kv-0.h 50
  switchover --stopping
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
  assert_not_called "localhost:6379 client unpause"
}

test_a_replica_sentinel_cannot_promote_may_be_behind() {
  cluster_ready
  kvrocks_replica kv-2.h kv-0.h 50
  sentinel_replicas localhost "kv-1.h slave 300 100" "kv-2.h slave,s_down 300 100"
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
}

test_a_replica_with_priority_0_may_be_behind() {
  cluster_ready
  kvrocks_replica kv-2.h kv-0.h 50
  sentinel_replicas localhost "kv-1.h slave 300 100" "kv-2.h slave 300 0"
  switchover
  assert_eq 0 "$STATUS" "exit status"
}

test_a_refused_failover_cancels_the_handover() {
  cluster_ready
  reply localhost:26379 "sentinel failover kvrocks" "NOGOODSLAVE No suitable replica to promote"
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_called "localhost:6379 client unpause"
}

test_an_unanswered_failover_that_did_start_is_seen_through() {
  cluster_ready
  hang_failover_request
  reply localhost:26379 "sentinel master kvrocks" "name
kvrocks
ip
kv-0.h
flags
master,failover_in_progress
config-epoch
1"
  sentinel_names kv-1.h kv-1.h 2
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
}

test_an_unanswered_failover_that_did_not_start_is_given_up() {
  cluster_ready
  hang_failover_request
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_called "localhost:6379 client unpause"
  assert_not_called "localhost:6379 slaveof"
}

test_a_master_that_will_not_step_down_keeps_its_writes_paused() {
  cluster_ready
  reply localhost:6379 "slaveof" "OK"
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
  assert_not_called "localhost:6379 client unpause"
}

test_a_failover_already_running_is_seen_through() {
  cluster_ready
  # Sentinel promotes kv-1 all the same, but answers that a failover was running already.
  mv "$WORLD/localhost:26379/sentinel_failover_kvrocks" "$WORLD/promote"
  handler localhost:26379 "sentinel failover kvrocks" <<'HANDLER'
sh "$WORLD/promote" >/dev/null
echo "INPROG Failover already in progress"
HANDLER
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
}

test_a_sentinel_that_missed_the_failover_is_not_followed() {
  cluster_ready
  # The failover is accepted but never completes, and kv-2's Sentinel still names the master
  # of an older epoch.
  reply localhost:26379 "sentinel failover kvrocks" "OK"
  sentinel_names kv-2.h kv-1.h 0
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "localhost:6379 slaveof"
  # The Sentinel that took the request still names this pod, with no failover running: it
  # gave the failover up, and writes resume.
  assert_called "localhost:6379 client unpause"
}

# Makes SENTINEL FAILOVER on the local Sentinel succeed, after which each Sentinel holds the
# view given as "<Sentinel host> <config epoch> <master>".
views_after_failover() {
  printf '%s\n' "$@" >"$WORLD/views-after-failover"
  handler localhost:26379 "sentinel failover kvrocks" <<'HANDLER'
while read -r sentinel epoch master; do
  dir="$WORLD/$sentinel:26379"
  printf '%s\n%s\n' "$master" 6379 >"$dir/sentinel_get-master-addr-by-name_kvrocks"
  printf 'name\nkvrocks\nip\n%s\nflags\nmaster\nconfig-epoch\n%s\n' "$master" "$epoch" >"$dir/sentinel_master_kvrocks"
done <"$WORLD/views-after-failover"
echo OK
HANDLER
}

# Two failovers this handover did not see: the newest views name this pod again.
test_an_older_view_does_not_outweigh_newer_ones_naming_this_pod() {
  cluster_ready
  views_after_failover "localhost 12 kv-0.h" "kv-1.h 12 kv-0.h" "kv-2.h 11 kv-1.h"
  switchover
  assert_not_called "localhost:6379 slaveof"
}

# One epoch promotes one pod: two names at the newest epoch tell nothing yet.
test_two_masters_at_the_newest_epoch_demote_nothing() {
  cluster_ready
  views_after_failover "localhost 12 kv-1.h" "kv-1.h 12 kv-2.h" "kv-2.h 1 kv-0.h"
  switchover
  assert_not_called "localhost:6379 slaveof"
}

# The leader of the failover names this pod with the new epoch until it switches the master.
test_the_new_master_at_the_newest_epoch_is_followed() {
  cluster_ready
  views_after_failover "localhost 12 kv-0.h" "kv-1.h 12 kv-1.h" "kv-2.h 1 kv-0.h"
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
}

test_the_newest_epoch_wins_over_an_older_one() {
  cluster_ready
  views_after_failover "localhost 12 kv-1.h" "kv-1.h 11 kv-2.h" "kv-2.h 11 kv-2.h"
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
  assert_not_called "localhost:6379 slaveof kv-2.h"
}

# Without its flags, an answer naming this pod does not tell that no failover runs.
test_an_answer_without_flags_is_not_taken_for_an_abandoned_failover() {
  cluster_ready
  reply localhost:26379 "sentinel failover kvrocks" "OK"
  reply localhost:26379 "sentinel master kvrocks" "name
kvrocks
ip
kv-0.h
config-epoch
1"
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "localhost:6379 client unpause"
  if grep -q 'abandoned' "$WORLD/out"; then
    fail "took the answer for an abandoned failover; output was:
$(cat "$WORLD/out")"
  fi
}

# The failover request is accepted, then no Sentinel answers any more: each one asked costs
# the handover a full probe timeout.
silence_every_sentinel_on_failover() {
  handler localhost:26379 "sentinel failover kvrocks" <<'HANDLER'
for sentinel in localhost kv-1.h kv-2.h; do
  touch "$WORLD/$sentinel:26379/hang"
done
echo OK
HANDLER
}

test_the_pause_is_renewed_in_time_when_every_sentinel_falls_silent() {
  cluster_ready
  record_pauses
  silence_every_sentinel_on_failover
  export SWITCHOVER_PAUSE_MS=4000 SENTINEL_FAILOVER_TIMEOUT_MS=9000
  switchover
  assert_no_gap_between_pauses
}

# Silent Sentinels may be promoting a replica all the same: writes resumed here would be lost.
test_a_failover_no_sentinel_shows_the_end_of_does_not_resume_writes() {
  cluster_ready
  silence_every_sentinel_on_failover
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "localhost:6379 client unpause"
  grep -q 'no Sentinel shows how the failover ended' "$WORLD/out" || fail "no word of the unknown outcome; output was:
$(cat "$WORLD/out")"
  if grep -q 'abandoned' "$WORLD/out"; then
    fail "took the silence for an abandoned failover; output was:
$(cat "$WORLD/out")"
  fi
}

test_no_handover_without_the_config_epoch_of_sentinel() {
  cluster_ready
  # The local Sentinel names kv-0 when picked, then stops giving its config epoch.
  handler localhost:26379 "sentinel master kvrocks" <<'HANDLER'
reads=$(($(cat "$WORLD/epoch-reads" 2>/dev/null || echo 0) + 1))
echo "$reads" >"$WORLD/epoch-reads"
printf 'name\nkvrocks\nip\nkv-0.h\nflags\nmaster\n'
[ "$reads" -gt 2 ] || printf 'config-epoch\n1\n'
HANDLER
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "client pause"
}

test_an_unreadable_offset_cancels_the_handover_at_once() {
  cluster_ready
  reply localhost:6379 "info replication" "# Replication
role:master
connected_slaves:2"
  started=$(date +%s%3N)
  switchover
  elapsed=$(($(date +%s%3N) - started))
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
  assert_called "localhost:6379 client unpause"
  grep -q 'cannot read the replication offset' "$WORLD/out" || fail "no reason given; output was:
$(cat "$WORLD/out")"
  # Waiting for the replicas would take until the deadline, 2.5 s in.
  [ "$elapsed" -lt 2000 ] || fail "gave up after $elapsed ms"
}

test_a_write_that_got_past_the_pause_cancels_the_handover() {
  cluster_ready
  # kv-2 answers with every write the master held at the pause, and the master takes one more.
  handler kv-2.h:6379 "info replication" <<'HANDLER'
printf '# Replication\nrole:master\nconnected_slaves:2\nmaster_repl_offset:101\n' \
  >"$WORLD/localhost:6379/info_replication"
printf '# Replication\nrole:slave\nmaster_host:kv-0.h\nmaster_port:6379\nmaster_link_status:up\nmaster_sync_in_progress:0\nslave_repl_offset:100\n'
HANDLER
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
  assert_called "localhost:6379 client unpause"
  grep -q 'moved past offset 100' "$WORLD/out" || fail "no reason given; output was:
$(cat "$WORLD/out")"
}

slow_to_answer() { # $1: host:port, $2: command, whose reply already set comes 0.45 s late
  file="$WORLD/$1/$(printf '%s' "$2" | tr '[:upper:] ' '[:lower:]_')"
  mv "$file" "$file.reply"
  handler "$1" "$2" <<HANDLER
sleep 0.45
cat "$file.reply"
HANDLER
}

test_checks_that_eat_the_pause_cancel_the_handover_before_the_request() {
  cluster_ready
  for host in kv-1.h kv-2.h; do
    slow_to_answer "$host:6379" "info replication"
  done
  slow_to_answer localhost:26379 "sentinel replicas kvrocks"
  # Checking the replicas then takes about 0.9 s, and checking them again 1.35 s: 2.3 s in,
  # past the 1.7 s at which a request of up to 1 s, then the renewal, no longer fit.
  export SWITCHOVER_PAUSE_MS=3200
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
  grep -q 'the checks took too long' "$WORLD/out" || fail "no reason given; output was:
$(cat "$WORLD/out")"
}

test_giving_up_leaves_a_pause_of_the_fencing_alone() {
  cluster_ready
  kvrocks_replica kv-2.h kv-0.h 50
  held_by fencing 60000
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "localhost:6379 client unpause"
  grep -q 'the fencing still holds them' "$WORLD/out" || fail "no word of the fencing; output was:
$(cat "$WORLD/out")"
}

test_a_pause_of_the_fencing_that_ran_out_does_not_hold_writes() {
  cluster_ready
  kvrocks_replica kv-2.h kv-0.h 50
  held_by fencing -1000
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_called "localhost:6379 client unpause"
}

test_a_pause_that_could_not_be_put_back_is_reported() {
  cluster_ready
  kvrocks_replica kv-2.h kv-0.h 50
  repause_refused_while_held_by fencing
  switchover
  assert_eq 1 "$STATUS" "exit status"
  grep -q 'WARNING: .*writes may go through' "$WORLD/out" || fail "no warning; output was:
$(cat "$WORLD/out")"
  if grep -q 'writes stay paused' "$WORLD/out"; then
    fail "claims writes stay paused; output was:
$(cat "$WORLD/out")"
  fi
}

wait_until() { # $1: a condition, as shell code. Fails after 10 s.
  tries=0
  until eval "$1"; do
    tries=$((tries + 1))
    [ "$tries" -lt 100 ] || fail "still waiting for: $1"
    sleep 0.1
  done
}

test_a_lost_session_after_the_failover_does_not_stop_the_handover() {
  cluster_ready
  # Accepted, and the new master comes later.
  reply localhost:26379 "sentinel failover kvrocks" "OK"
  /scripts/kvrocks-switchover.sh >"$WORLD/out" 2>&1 &
  pid=$!
  wait_until 'calls | grep -q "sentinel failover"'
  failover=$(line_of "sentinel failover")
  # The first pause renewed after the request: the script waits for the new master.
  wait_until "calls | tail -n +$((failover + 1)) | grep -q 'client pause'"
  kill -HUP "$pid"
  kill -TERM "$pid"
  for sentinel in localhost kv-1.h kv-2.h; do
    sentinel_names "$sentinel" kv-1.h 2
  done
  STATUS=0
  wait "$pid" || STATUS=$?
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
}

# The first failover request is accepted and never completes; any later one is refused.
first_failover_never_completes() {
  handler localhost:26379 "sentinel failover kvrocks" <<'HANDLER'
if [ -e "$WORLD/failover-requested" ]; then
  echo "NOGOODSLAVE No suitable replica to promote"
else
  touch "$WORLD/failover-requested"
  echo OK
fi
HANDLER
}

# Two handovers in one pod share one write pause: the second, giving up, would lift the pause
# the first still needs while Sentinel promotes a replica.
test_a_second_handover_refuses_and_leaves_the_pause_alone() {
  cluster_ready
  first_failover_never_completes
  SENTINEL_FAILOVER_TIMEOUT_MS=8000 /scripts/kvrocks-switchover.sh --stopping >"$WORLD/first" 2>&1 &
  first=$!
  wait_until 'calls | grep -q "sentinel failover"'
  switchover
  # Past the request, the first one ignores TERM.
  kill -KILL "$first"
  wait "$first" || true
  assert_eq 1 "$STATUS" "exit status"
  grep -q 'another handover is running' "$WORLD/out" || fail "no word of the other handover; output was:
$(cat "$WORLD/out")"
  assert_not_called "localhost:6379 client unpause"
  [ "$(cat "$WRITE_HOLDS_DIR/handover")" -gt "$(date +%s%3N)" ] ||
    fail "the first handover must still hold the writes"
}

test_a_lock_left_by_a_dead_handover_does_not_block_the_next() {
  cluster_ready
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  echo "$dead" >"$WORLD/handover.lock"
  switchover
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
}

# PIDs come back fast in the pod's shared process namespace.
test_a_lock_whose_pid_went_to_another_process_does_not_block_the_next() {
  cluster_ready
  sleep 30 &
  other=$!
  echo "$other" >"$WORLD/handover.lock"
  switchover
  kill "$other"
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
}

test_the_lock_is_given_back_when_a_handover_ends() {
  cluster_ready
  reply localhost:26379 "sentinel failover kvrocks" "NOGOODSLAVE No suitable replica to promote"
  switchover
  assert_eq 1 "$STATUS" "exit status of the handover that gives up"
  [ ! -e "$WORLD/handover.lock" ] || fail "a handover that gave up kept the lock"
  promote_on_failover localhost kv-1.h 2
  switchover
  assert_eq 0 "$STATUS" "exit status of the handover that completes"
  [ ! -e "$WORLD/handover.lock" ] || fail "a handover that completed kept the lock"
}

# A cat for the handovers A and B ($WHO), run with $WORLD/bin first in their PATH. Each one's
# first read of the stale lock $1 returns once both have read it, and B's once A has put
# something else in the lock: both judge it stale before either takes it over.
both_read_the_stale_lock() { # $1: content of the stale lock
  mkdir -p "$WORLD/bin"
  cat >"$WORLD/bin/cat" <<WRAPPER
#!/bin/sh
real=$(command -v cat)
lock="\$WORLD/handover.lock"
[ "\$1" = "\$lock" ] || exec "\$real" "\$@"
seen=\$("\$real" "\$lock")
if [ "\$seen" = "$1" ] && [ ! -e "\$WORLD/read-\$WHO" ]; then
  touch "\$WORLD/read-\$WHO"
  tries=0
  while [ "\$tries" -lt 100 ]; do
    if [ -e "\$WORLD/read-A" ] && [ -e "\$WORLD/read-B" ] &&
      { [ "\$WHO" = A ] || [ "\$("\$real" "\$lock" 2>/dev/null)" != "$1" ]; }; then
      break
    fi
    tries=\$((tries + 1))
    sleep 0.05
  done
fi
printf '%s\n' "\$seen"
WRAPPER
  chmod +x "$WORLD/bin/cat"
}

# Two handovers find the lock of one that was killed: only one of them may take it over.
test_two_handovers_that_find_a_stale_lock_do_not_both_take_it() {
  cluster_ready
  first_failover_never_completes
  sh -c 'exit 0' &
  dead=$!
  wait "$dead"
  echo "$dead" >"$WORLD/handover.lock"
  both_read_the_stale_lock "$dead"
  PATH="$WORLD/bin:$PATH" WHO=A SENTINEL_FAILOVER_TIMEOUT_MS=8000 \
    /scripts/kvrocks-switchover.sh --stopping >"$WORLD/first" 2>&1 &
  first=$!
  STATUS=0
  PATH="$WORLD/bin:$PATH" WHO=B timeout 30 /scripts/kvrocks-switchover.sh >"$WORLD/out" 2>&1 || STATUS=$?
  lock=$(cat "$WORLD/handover.lock" 2>/dev/null) || true
  # Past the request, the first one ignores TERM.
  kill -KILL "$first"
  wait "$first" || true
  assert_eq 1 "$STATUS" "exit status of the second handover"
  grep -q 'another handover is running' "$WORLD/out" || fail "the second handover ran; its output was:
$(cat "$WORLD/out")
and the first one's:
$(cat "$WORLD/first")"
  assert_eq "$first" "$lock" "PID in the lock"
  assert_not_called "localhost:6379 client unpause"
}

# A handover only deletes the lock while it holds its PID.
test_a_handover_leaves_a_lock_that_is_no_longer_its_own() {
  cluster_ready
  handler localhost:26379 "sentinel failover kvrocks" <<'HANDLER'
echo 4242 >"$WORLD/handover.lock"
echo "NOGOODSLAVE No suitable replica to promote"
HANDLER
  switchover
  assert_eq 1 "$STATUS" "exit status"
  assert_eq 4242 "$(cat "$WORLD/handover.lock" 2>/dev/null)" "PID in the lock"
}

# The failover request gets no answer within the script's timeout.
hang_failover_request() {
  handler localhost:26379 "sentinel failover kvrocks" <<'HANDLER'
sleep 3600
HANDLER
}

# --to kv-2: kv-2 reports priority 100; setting it makes the local Sentinel read it at once,
# and a failover then promotes kv-2.
steered_cluster_ready() {
  cluster_ready
  reply kv-2.h:6379 "config get slave-priority" "slave-priority
100"
  reply kv-2.h:6379 "config rewrite" "OK"
  handler kv-2.h:6379 "config set slave-priority" <<'HANDLER'
printf 'name\nkv-1.h:6379\nip\nkv-1.h\nflags\nslave\nlast-ok-ping-reply\n300\nslave-priority\n100\nname\nkv-2.h:6379\nip\nkv-2.h\nflags\nslave\nlast-ok-ping-reply\n300\nslave-priority\n%s\n' "$4" \
  >"$WORLD/localhost:26379/sentinel_replicas_kvrocks"
echo OK
HANDLER
  promote_on_failover localhost kv-2.h 2
}

line_of() { # $1: start of a call. Its first line number among the calls.
  calls | grep -n -F -- "$1" | head -n 1 | cut -d: -f1
}

test_to_promotes_the_target_and_restores_its_priority() {
  steered_cluster_ready
  switchover --to kv-2
  assert_eq 0 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-2.h 6379"
  steered=$(line_of "kv-2.h:6379 config set slave-priority 1")
  paused=$(line_of "localhost:6379 client pause")
  failover=$(line_of "localhost:26379 sentinel failover kvrocks")
  restored=$(line_of "kv-2.h:6379 config set slave-priority 100")
  [ -n "$steered" ] && [ "$steered" -lt "$paused" ] ||
    fail "Sentinel must know the target before writes are paused"
  [ -n "$restored" ] && [ "$restored" -gt "$failover" ] ||
    fail "the priority of the target must come back after the failover"
  assert_called "kv-2.h:6379 config rewrite"
}

test_to_fails_when_sentinel_promotes_another_replica() {
  steered_cluster_ready
  promote_on_failover localhost kv-1.h 2
  switchover --to kv-2
  assert_eq 3 "$STATUS" "exit status"
  assert_called "localhost:6379 slaveof kv-1.h 6379"
  assert_called "kv-2.h:6379 config set slave-priority 100"
  grep -q 'not kv-2.h' "$WORLD/out" || fail "no error naming the target; output was:
$(cat "$WORLD/out")"
}

test_to_a_replica_sentinel_cannot_promote_hands_nothing_over() {
  steered_cluster_ready
  sentinel_replicas localhost "kv-1.h slave 300 100" "kv-2.h s_down,slave 300 100"
  switchover --to kv-2
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "client pause"
  assert_not_called "config set slave-priority"
}

test_to_gives_up_before_pausing_when_sentinel_does_not_read_the_priority() {
  steered_cluster_ready
  reply kv-2.h:6379 "config set slave-priority" "OK"
  export INFO_SEEN_TIMEOUT_SECONDS=1
  switchover --to kv-2
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "localhost:6379 client pause"
  assert_called "kv-2.h:6379 config set slave-priority 100"
}

test_to_restores_the_priority_when_the_handover_gives_up() {
  steered_cluster_ready
  kvrocks_replica kv-1.h kv-0.h 50
  switchover --to kv-2
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
  assert_called "localhost:6379 client unpause"
  assert_called "kv-2.h:6379 config set slave-priority 100"
}

test_to_a_lost_session_before_the_failover_gives_everything_back() {
  steered_cluster_ready
  # kv-1 is behind: the script waits for it, writes paused.
  kvrocks_replica kv-1.h kv-0.h 50
  /scripts/kvrocks-switchover.sh --to kv-2 >"$WORLD/out" 2>&1 &
  pid=$!
  wait_until 'calls | grep -q "localhost:6379 client pause"'
  kill -HUP "$pid"
  STATUS=0
  wait "$pid" || STATUS=$?
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
  assert_called "localhost:6379 client unpause"
  assert_called "kv-2.h:6379 config set slave-priority 100"
}

test_a_lost_session_while_writes_are_being_paused_gives_them_back() {
  cluster_ready
  # The signal lands while Kvrocks is still taking the pause: once it has answered, the
  # pause holds although the script never saw the answer.
  handler localhost:6379 "client pause" <<'HANDLER'
sleep 1
echo OK
HANDLER
  /scripts/kvrocks-switchover.sh >"$WORLD/out" 2>&1 &
  pid=$!
  wait_until 'calls | grep -q "localhost:6379 client pause"'
  kill -HUP "$pid"
  STATUS=0
  wait "$pid" || STATUS=$?
  assert_eq 1 "$STATUS" "exit status"
  assert_not_called "sentinel failover"
  assert_called "localhost:6379 client unpause"
}

test_to_warns_when_the_priority_cannot_be_given_back() {
  steered_cluster_ready
  # kv-2 takes the lowest priority, then refuses its old one.
  mv "$WORLD/kv-2.h:6379/config_set_slave-priority" "$WORLD/steer"
  handler kv-2.h:6379 "config set slave-priority" <<'HANDLER'
if [ "$4" != 1 ]; then
  echo "ERR unavailable"
  exit 0
fi
exec sh "$WORLD/steer" "$@"
HANDLER
  switchover --to kv-2
  assert_eq 0 "$STATUS" "exit status"
  grep -q 'WARNING: could not give kv-2.h its priority 100 back' "$WORLD/out" ||
    fail "no warning; output was:
$(cat "$WORLD/out")"
}

test_to_the_master_itself_changes_nothing() {
  steered_cluster_ready
  switchover --to kv-0
  assert_eq 0 "$STATUS" "exit status"
  assert_not_called "client pause"
  assert_not_called "config set"
}

test_an_unknown_option_is_refused() {
  cluster_ready
  switchover --bogus
  assert_eq 2 "$STATUS" "exit status"
  assert_not_called "client pause"
}
