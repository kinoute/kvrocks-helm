#!/bin/sh
# Hands the master role over to an up-to-date replica without losing acknowledged writes.
# Does nothing on a replica. Runs from the preStop hook; run it by hand before maintenance:
#   kubectl exec <pod> -c kvrocks -- /scripts/kvrocks-switchover.sh
#
# Why not a plain SENTINEL FAILOVER: Sentinel promotes a replica while the old master keeps
# accepting writes for several seconds, and those writes are discarded once it is demoted.
# So client writes are paused first, every replica Sentinel might promote is proven to hold
# every write, and the old master is demoted as soon as the switch is announced.
#
# The pause must stay shorter than Sentinel's down-after-milliseconds: a paused master
# stops answering Sentinel's own PUBLISH and would be declared down.
#
# With --stopping (the preStop hook), writes stay paused when the handover gives up. The
# pod is about to stop, and the failover that follows then promotes an up-to-date replica.
#
# With --to <pod>, Sentinel promotes that replica: before a Kvrocks upgrade, the master moves
# to the pod the rolling update restarts last. Run it on the master.
#
# One handover at a time in a pod: they would share one write pause, and the second, giving
# up, would lift the pause the first still needs. A second one refuses before it touches
# anything, the preStop hook included: a pod told to stop during a handover run by hand then
# stops as after a failed handover, and Sentinel fails it over once it is gone.
#
# Exit status: 0 handed over, or nothing to hand over; 1 the handover did not happen or did
# not complete; 2 usage; 3 handed over, but Sentinel promoted another pod than --to asked.
set -eu
SCRIPT_NAME=kvrocks-switchover
# shellcheck source=common.sh
. /scripts/common.sh

POLL_SECONDS=0.1
# A replica or a Sentinel that is gone must not eat the write pause.
PROBE_TIMEOUT_SECONDS=0.5
# The failover must be requested this long before the write pause expires.
REQUEST_MARGIN_MS=2500
# Sentinel answers a failover request at once, unless something blocks it for a moment.
FAILOVER_REQUEST_TIMEOUT_SECONDS=1
# Time to renew the write pause once Sentinel has answered the request.
RENEWAL_MARGIN_MS=500
DEMOTE_ATTEMPTS=30
# Sentinel promotes the up-to-date replica with the lowest priority; the default is 100.
TARGET_PRIORITY=1
# Sentinel reads the INFO of each replica every ten seconds: the priority and the role it
# reports. The chart counts this wait in the grace period of the pods.
INFO_SEEN_TIMEOUT_SECONDS=${INFO_SEEN_TIMEOUT_SECONDS:-15}
USAGE="usage: kvrocks-switchover.sh [--stopping] [--to <pod name>]"

stopping=no
target=""
while [ $# -gt 0 ]; do
  case "$1" in
    --stopping) stopping=yes ;;
    --to)
      if [ $# -lt 2 ]; then
        log "$USAGE"
        exit 2
      fi
      target="$2.$KVROCKS_PEERS_DOMAIN"
      shift
      ;;
    *)
      log "$USAGE"
      exit 2
      ;;
  esac
  shift
done

# What the EXIT trap undoes: writes paused before Sentinel accepted the failover, the
# priority given to the target, and the lock.
writes_held=no
target_priority=""
lock_held=no

# Whether $1 is the PID of another handover still running. The containers of the pod share
# one process namespace, where PIDs come back fast: the command line tells a handover apart.
handover_runs() { # $1: PID
  case "$1" in
    "" | *[!0-9]*) return 1 ;;
  esac
  [ "$1" != "$$" ] || return 1
  { tr '\0' ' ' <"/proc/$1/cmdline"; } 2>/dev/null | grep -q -F kvrocks-switchover.sh
}

# Takes the lock, or fails and prints the PID of the handover that holds it. A hard link
# fails when the lock exists, and the lock has its content as soon as it does.
take_handover_lock() {
  local holder="" taken=no
  printf '%s\n' "$$" >"$HANDOVER_LOCK.$$"
  if ln "$HANDOVER_LOCK.$$" "$HANDOVER_LOCK" 2>/dev/null; then
    taken=yes
  else
    holder=$(cat "$HANDOVER_LOCK" 2>/dev/null) || true
    if ! handover_runs "$holder"; then
      # Left by a handover that was killed. Two handovers may find it at the same moment:
      # only the one that makes the recovery directory takes it over, and only while it
      # still holds the PID found dead. The other one refuses, as before a live handover.
      if mkdir "$HANDOVER_LOCK.recovery" 2>/dev/null; then
        if [ "$(cat "$HANDOVER_LOCK" 2>/dev/null)" = "$holder" ]; then
          rm -f "$HANDOVER_LOCK"
        fi
        if ln "$HANDOVER_LOCK.$$" "$HANDOVER_LOCK" 2>/dev/null; then
          taken=yes
        else
          holder=$(cat "$HANDOVER_LOCK" 2>/dev/null) || true
        fi
        rmdir "$HANDOVER_LOCK.recovery"
      else
        holder=""
      fi
    fi
  fi
  rm -f "$HANDOVER_LOCK.$$"
  if [ "$taken" = no ]; then
    printf '%s\n' "${holder:-unknown}"
    return 1
  fi
}

# The replicas this Sentinel could promote. It ranks them with offsets it read up to ten
# seconds earlier, so any of them may win: every one must be up to date.
promotion_candidates() ( # $1: Sentinel host. A subshell: the timeout stays local.
  CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
  promotable_replicas "$1"
)

# Sentinel goes into TILT mode for 30 s after it was stalled for more than 2 s, by a busy
# node for instance. It still answers then, OK to a failover request too, but runs nothing.
sentinel_in_tilt() { # $1: Sentinel host
  local tilt
  tilt=$(
    CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
    sentinel_cli "$1" info sentinel | tr -d '\r' | sed -n 's/^sentinel_tilt://p'
  )
  [ "$tilt" = 1 ]
}

# The Sentinel that will run the failover: among those that name this pod as master, the
# one that could promote the most replicas. One in TILT mode would start the failover only
# when it leaves TILT, writes paused until then: it is picked only when all of them are.
pick_sentinel() {
  local host master count best="" best_count=0 tilted=""
  for host in localhost $(peer_fqdns); do
    master=$(
      CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
      sentinel_master "$host"
    )
    [ "$master" = "$(self_fqdn)" ] || continue
    if sentinel_in_tilt "$host"; then
      tilted=${tilted:-$host}
      continue
    fi
    count=$(promotion_candidates "$host" | wc -l)
    if [ -z "$best" ] || [ "$count" -gt "$best_count" ]; then
      best=$host
      best_count=$count
    fi
  done
  if [ -z "$best" ] && [ -n "$tilted" ]; then
    log "every Sentinel that names this pod as master is in TILT mode: writes stay paused until $tilted leaves it, up to 30 s"
    best=$tilted
  fi
  [ -n "$best" ] || return 1
  printf '%s\n' "$best"
}

# The priority Sentinel last read from a replica.
sentinel_priority_of() { # $1: Sentinel host, $2: replica host
  (
    CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
    sentinel_cli "$1" sentinel replicas "$SENTINEL_MASTER_NAME"
  ) | tr -d '\r' | paste - - | awk -F '\t' -v replica="$2" '
    $1 == "ip" { host = $2 }
    ($1 == "slave-priority" || $1 == "replica-priority") && host == replica { print $2 }'
}

# Gives the target the lowest priority, and waits until the Sentinel that will run the
# failover has read it. Done before writes are paused: that can take ten seconds.
steer_to_target() {
  local deadline
  if ! printf '%s\n' "$candidates" | grep -q -x -F "$target"; then
    log "$target is not a replica Sentinel could promote, no handover"
    exit 1
  fi
  target_priority=$(kv_cli "$target" config get slave-priority | tr -d '\r' | sed -n 2p)
  if [ -z "$target_priority" ]; then
    log "cannot read the priority of $target, no handover"
    exit 1
  fi
  kv_cli "$target" config set slave-priority "$TARGET_PRIORITY" >/dev/null
  deadline=$(($(now_ms) + INFO_SEEN_TIMEOUT_SECONDS * 1000))
  until [ "$(sentinel_priority_of "$sentinel" "$target")" = "$TARGET_PRIORITY" ]; do
    if [ "$(now_ms)" -ge "$deadline" ]; then
      log "Sentinel did not read the new priority of $target in time, no handover"
      exit 1
    fi
    sleep "$POLL_SECONDS"
  done
}

# The candidates a Sentinel last saw report themselves as master, as "<Sentinel> <replica>".
# A Sentinel that does not answer adds none.
candidates_seen_as_master() {
  local host listed
  listed=" $(printf '%s\n' "$candidates" | tr '\n' ' ')"
  for host in localhost $(peer_fqdns); do
    (
      CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
      sentinel_cli "$host" sentinel replicas "$SENTINEL_MASTER_NAME"
    ) | tr -d '\r' | paste - - | awk -F '\t' -v sentinel="$host" -v listed="$listed" '
      $1 == "ip" { replica = $2 }
      $1 == "role-reported" && $2 == "master" && index(listed, " " replica " ") { print sentinel, replica }'
  done
}

# A replica that a peer Sentinel still holds for a master, from an INFO it read up to ten
# seconds earlier, does not stay promoted: that peer takes the promotion for a replica gone
# rogue and turns it back into a replica (+convert-to-slave). The failover then waits out its
# timeout and gives up, writes paused all along. It happens to a pod that was master a few
# seconds before, when a peer read its INFO just before it stepped down: a rolling update
# right after a handover. Done before writes are paused: that can take ten seconds.
# Past the timeout the handover goes on all the same: Sentinel may promote another candidate,
# and giving up now would leave the same failover to follow once this pod stops.
wait_until_seen_as_replicas() {
  local seen deadline
  seen=$(candidates_seen_as_master)
  [ -n "$seen" ] || return 0
  printf '%s\n' "$seen" | while read -r host replica; do
    log "the Sentinel on $host last saw $replica report itself as master"
  done
  log "waiting until every Sentinel reads it again, up to $INFO_SEEN_TIMEOUT_SECONDS s"
  deadline=$(($(now_ms) + INFO_SEEN_TIMEOUT_SECONDS * 1000))
  while [ -n "$seen" ]; do
    if [ "$(now_ms)" -ge "$deadline" ]; then
      log "WARNING: a Sentinel still sees a replica as master: handing over all the same, and if Sentinel promotes that replica, it may turn it back and give the failover up after $((SENTINEL_FAILOVER_TIMEOUT_MS / 1000)) s"
      return 0
    fi
    sleep "$POLL_SECONDS"
    seen=$(candidates_seen_as_master)
  done
}

# Read on the replica itself: the master's own `lag` field does not drop to 0 at rest,
# and WAIT is blocked by the write pause.
replica_has_offset() { # $1: replica host, $2: offset to reach
  local offset
  offset=$(
    CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
    kv_info_field "$1" slave_repl_offset
  )
  [ -n "$offset" ] && [ "$offset" -ge "$2" ]
}

all_caught_up() { # $1: offset to reach, $2: replica hosts
  local host
  for host in $2; do
    replica_has_offset "$host" "$1" || return 1
  done
}

wait_until_caught_up() { # $1: offset to reach, $2: replica hosts, $3: deadline
  while [ "$(now_ms)" -lt "$3" ]; do
    if all_caught_up "$1" "$2"; then
      return 0
    fi
    sleep "$POLL_SECONDS"
  done
  return 1
}

# Fails when this Kvrocks cannot pause writes: CLIENT PAUSE WRITE came with Kvrocks 2.16.0.
pause_writes() {
  [ "$(hold_writes handover "$SWITCHOVER_PAUSE_MS")" = "OK" ]
}

resume_writes() {
  local holder status=0
  holder=$(release_hold handover) || status=$?
  case "$status" in
    0) ;;
    2) log "WARNING: the $holder holds writes paused, but Kvrocks did not pause them again after this handover let go: writes may go through" ;;
    *) log "writes stay paused, the $holder still holds them" ;;
  esac
}

release_writes() {
  if [ "$stopping" = no ]; then
    resume_writes
  fi
}

# Left with the lowest priority, the target would be promoted first at any failover, even
# far behind the others, until it restarts.
restore_target_priority() {
  if [ "$(kv_cli "$target" config set slave-priority "$target_priority")" != "OK" ]; then
    log "WARNING: could not give $target its priority $target_priority back: until it restarts, Sentinel promotes it first at any failover, even behind; run CONFIG SET slave-priority $target_priority on it, or restart it"
    return 0
  fi
  kv_cli "$target" config rewrite >/dev/null || true
}

cleanup() {
  # A second signal must not cut the cleanup short.
  trap '' INT TERM HUP PIPE
  if [ "$writes_held" = yes ]; then
    release_writes
  fi
  if [ -n "$target_priority" ]; then
    restore_target_priority
  fi
  # Only while it holds this PID: a lock taken over by another handover is that one's.
  if [ "$lock_held" = yes ] && [ "$(cat "$HANDOVER_LOCK" 2>/dev/null)" = "$$" ]; then
    rm -f "$HANDOVER_LOCK"
  fi
}

# Sentinel has accepted the failover: a new master is on its way, however long it takes.
# Writes stay held all along, because any write accepted here from now on would be lost.
# Fails once the failover timeout is over with no Sentinel naming a new master. That alone
# does not tell that Sentinel gave up (see failover_abandoned): Sentinels that do not answer
# may be promoting a replica all the same.
# Only the views of the newest epoch count, and only once it is later than the one before the
# request: a Sentinel that missed failovers may still name an older master. Among them, the
# ones that name this pod are left out: the leader keeps naming it with the new epoch until
# it switches the master, while its peers already name the promoted replica. One epoch
# promotes one pod: two other names at the newest epoch tell nothing yet.
wait_for_new_master() { # $1: config epoch before the request. Prints the new master.
  local master deadline
  deadline=$(($(now_ms) + SENTINEL_FAILOVER_TIMEOUT_MS))
  while [ "$(now_ms)" -lt "$deadline" ]; do
    pause_writes || true
    master=$(views_of_every_sentinel |
      awk -v epoch="$1" -v self="$(self_fqdn)" '
        NR == 1 { newest = $1 + 0 }
        $1 + 0 == newest && $2 != self && !($2 in named) { named[$2] = 1; count++; master = $2 }
        END { if (newest > epoch + 0 && count == 1) print master }')
    if [ -n "$master" ]; then
      printf '%s\n' "$master"
      return 0
    fi
    sleep "$POLL_SECONDS"
  done
  return 1
}

# The views of the Sentinels that answer, the most recent first. Asked all at once, with
# short timeouts: Sentinels that are gone or stalled cost one probe, not one each, and the
# write pause is renewed long before it runs out.
views_of_every_sentinel() {
  local host
  for host in localhost $(peer_fqdns); do
    (
      CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
      sentinel_view "$host"
    ) &
  done | sort -k1,1nr -k2,2
}

# Fails if this pod is still master after a few seconds. Writes then stay paused until the
# pause expires; by then the fencing sidecar holds them, as the Sentinels name another pod.
demote_to() { # $1: new master
  local attempt=0
  until [ "$(kv_role localhost)" = "slave" ]; do
    if [ "$attempt" -ge "$DEMOTE_ATTEMPTS" ]; then
      return 1
    fi
    pause_writes || true
    kv_cli localhost slaveof "$1" "$KVROCKS_PORT" >/dev/null || true
    attempt=$((attempt + 1))
    sleep "$POLL_SECONDS"
  done
  # Clients blocked by the pause must reconnect to the new master, not write here.
  kv_cli localhost client kill type normal >/dev/null || true
  kv_cli localhost config rewrite >/dev/null || true
}

# What a Sentinel says of the master it watches: "<master> <flags>", or nothing when it does
# not answer, or leaves either out: without the flags, no one can tell a failover runs.
sentinel_master_status() ( # $1: Sentinel host. A subshell: the timeout stays local.
  CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
  sentinel_cli "$1" sentinel master "$SENTINEL_MASTER_NAME" | tr -d '\r' | paste - - |
    awk -F '\t' '$1 == "ip" { master = $2 } $1 == "flags" { flags = $2 }
      END { if (master != "" && flags != "") print master, flags }'
)

# Once no Sentinel named a new master in time: did Sentinel give the failover up? Only the
# Sentinel that took the request can say so, by naming this pod with no failover running.
failover_abandoned() { # $1: Sentinel host
  case "$(sentinel_master_status "$1")" in
    "$(self_fqdn) "*failover_in_progress*) return 1 ;;
    "$(self_fqdn) "*) return 0 ;;
    *) return 1 ;;
  esac
}

# After a request that got no answer: did Sentinel start the failover all the same?
# Succeeds if it did, or if it cannot tell: a failover running unseen would lose any write
# accepted here, so writes stay held. Fails only once the Sentinel answers that nothing
# started, which makes giving up safe.
failover_started() { # $1: Sentinel host, $2: deadline
  local status
  while [ "$(now_ms)" -lt "$2" ]; do
    pause_writes || true
    status=$(sentinel_master_status "$1") || true
    case "$status" in
      "") ;;
      "$(self_fqdn) "*failover_in_progress*) return 0 ;;
      "$(self_fqdn) "*) return 1 ;;
      *) return 0 ;;
    esac
    sleep "$POLL_SECONDS"
  done
  return 0
}

give_up() { # $1: why. The EXIT trap releases the writes, unless the pod is stopping.
  log "$1, giving up"
  if [ "$stopping" = yes ]; then
    log "writes stay paused until this pod stops"
  fi
  exit 1
}

trap cleanup EXIT
# Ctrl-C, a kill, or a kubectl session that is lost: until Sentinel accepts the failover,
# stopping is safe, and the EXIT trap gives back the writes and the target's priority.
trap 'exit 1' INT TERM HUP PIPE

case "$(kv_role localhost)" in
  slave)
    named=$(
      CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
      sentinel_master localhost
    ) || true
    log "not the master, nothing to hand over (the Sentinel here names ${named:-no master})"
    exit 0
    ;;
  unknown)
    log "the local Kvrocks does not answer, no handover"
    exit 1
    ;;
esac

if [ "$target" = "$(self_fqdn)" ]; then
  log "already the master"
  exit 0
fi

# Taken in a subshell, where $$ is still the PID of this script.
if ! holder=$(take_handover_lock); then
  log "another handover is running in this pod (pid $holder): nothing done here"
  exit 1
fi
lock_held=yes

if ! sentinel=$(pick_sentinel); then
  log "no Sentinel names this pod as master, nothing to hand over"
  exit 1
fi
epoch_before=$(sentinel_epoch "$sentinel")
if [ -z "$epoch_before" ]; then
  log "Sentinel does not give its config epoch, no handover"
  exit 1
fi
candidates=$(promotion_candidates "$sentinel")
if [ -z "$candidates" ]; then
  log "Sentinel has no replica it could promote, nothing to hand over to"
  exit 1
fi
if [ -n "$target" ]; then
  steer_to_target
fi
wait_until_seen_as_replicas

started=$(now_ms)
pause_ends=$((started + SWITCHOVER_PAUSE_MS))
deadline=$((pause_ends - REQUEST_MARGIN_MS))
# A write accepted once the pause runs out could miss the replica Sentinel promotes: the
# pause must outlast the request and the renewal that follows it.
latest_request=$((pause_ends - FAILOVER_REQUEST_TIMEOUT_SECONDS * 1000 - RENEWAL_MARGIN_MS))
# Until Sentinel accepts the failover, giving up is safe: writes simply resume here. Held
# before the pause is asked for: a signal that lands while Kvrocks takes it must release it
# all the same, and releasing a pause that never took changes nothing.
writes_held=yes
if ! pause_writes; then
  log "ERROR: this Kvrocks cannot pause writes (CLIENT PAUSE WRITE needs Kvrocks 2.16.0 or later), no handover"
  exit 1
fi
target_offset=$(kv_info_field localhost master_repl_offset)
if [ -z "$target_offset" ]; then
  give_up "cannot read the replication offset of this Kvrocks"
fi

if ! wait_until_caught_up "$target_offset" "$candidates" "$deadline"; then
  give_up "a replica Sentinel could promote did not reach offset $target_offset in time"
fi
# A replica that came back in the meantime is a candidate too.
candidates=$(promotion_candidates "$sentinel")
if [ -z "$candidates" ] || ! all_caught_up "$target_offset" "$candidates"; then
  give_up "the replicas Sentinel could promote changed, and one of them is behind"
fi
# Kvrocks only holds the commands flagged as writes, and another one may still write: the
# replicas were checked against the offset read when writes stopped, and no later.
if [ "$(kv_info_field localhost master_repl_offset)" != "$target_offset" ]; then
  give_up "this Kvrocks moved past offset $target_offset during the write pause"
fi
if [ "$(now_ms)" -ge "$latest_request" ]; then
  give_up "the checks took too long: the write pause would run out before Sentinel answers"
fi

reply=$(
  CLI_TIMEOUT_SECONDS=$FAILOVER_REQUEST_TIMEOUT_SECONDS
  sentinel_cli "$sentinel" sentinel failover "$SENTINEL_MASTER_NAME"
) || true
case "$reply" in
  OK) ;;
  # This Sentinel runs a failover of this master already: a new master is on its way too.
  INPROG*) log "Sentinel is failing this master over already" ;;
  "")
    log "Sentinel did not answer the failover request in time"
    if ! failover_started "$sentinel" "$pause_ends"; then
      give_up "Sentinel did not start the failover"
    fi
    ;;
  *) give_up "Sentinel refused the failover: $reply" ;;
esac

# Past this point there is no giving up: see wait_for_new_master. Nor any stopping on a
# signal: until this pod steps down, it would take writes the new master never gets.
writes_held=no
trap '' INT TERM HUP PIPE
if ! new_master=$(wait_for_new_master "$epoch_before"); then
  if failover_abandoned "$sentinel"; then
    log "Sentinel abandoned the failover, this pod stays master"
    release_writes
    exit 1
  fi
  # Writes resumed here would be lost if another pod is master: left to the pause running
  # out, and then to the fencing, which holds them while no majority follows this pod.
  pause_writes || true
  log "ERROR: no Sentinel shows how the failover ended after $((SENTINEL_FAILOVER_TIMEOUT_MS / 1000)) s: another pod may be master. Writes are not resumed here: the pause runs out in $SWITCHOVER_PAUSE_MS ms, and the fencing holds them for as long as no majority follows this pod"
  exit 1
fi

if ! demote_to "$new_master"; then
  log "ERROR: $new_master is master but this pod did not step down; its writes stay paused"
  exit 1
fi
# HAProxy still sends clients here for a few seconds: it stops routing new connections to this
# pod within a second, but closes the sessions already open only after `haproxy.check.fall`
# failed role checks. A write that ran here now would be refused as read-only, an error most
# clients do not retry, and redis-py keeps the connection after it: every write that follows
# fails too. Held, a write never runs: Kvrocks looks at the pause before the role, and HAProxy
# closes the session first. The client then reconnects to the new master. The pause runs out
# on its own.
pause_writes || true
log "handed the master role over to $new_master at offset $target_offset"
if [ -n "$target" ] && [ "$new_master" != "$target" ]; then
  log "ERROR: Sentinel promoted $new_master, not $target: no write was lost, but the master is not where --to asked. Run the script again on the new master"
  exit 3
fi
