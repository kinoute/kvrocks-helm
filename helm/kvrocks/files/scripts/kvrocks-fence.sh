#!/bin/sh
# Sidecar that fences the master: it pauses client writes as long as nothing shows that the
# rest of the cluster still follows it.
#
# Kvrocks has no min-replicas-to-write. Without fencing, a master cut off from its peers
# keeps acknowledging writes on the connections already open to it, through an HAProxy
# that still reaches it, for as long as the partition lasts. Meanwhile a majority of
# Sentinels promotes another pod, and every one of those writes is lost when this pod
# rejoins as a replica. Fenced, it only loses what it took in before the missed checks.
#
# Only a master that the cluster followed once, then stopped following, is fenced. A master
# that was never followed has no client: HAProxy only routes to a pod a majority of
# Sentinels names. That is the case of a replica Sentinel is promoting, and fencing it would
# stall the failover itself: Sentinel's own messages to it would wait behind the pause.
#
# The rest of the cluster follows this master when a majority of Sentinels names it, or when
# enough replicas report a live link to it. The replicas matter during a cluster DNS outage:
# Sentinel resolves hostnames on the spot and stops answering for seconds at a time, while
# the replication links, already open, keep working. A master cut off from its peers loses
# both the Sentinels and the replicas.
#
# It only pauses and resumes writes and never changes a role: demoting this pod is left to
# Sentinel and sentinel-reconfig.sh, which know which of two views is the more recent.
set -u
SCRIPT_NAME=kvrocks-fence
# shellcheck source=common.sh
. /scripts/common.sh

CHECK_INTERVAL_SECONDS=0.5
# A Sentinel or a DNS lookup that does not answer within this time counts as lost.
PROBE_TIMEOUT_SECONDS=0.5
# How long a master may go without a majority before its writes are paused: a single slow
# answer must not stop a healthy master.
FENCE_AFTER_MS=2000
# A pause is renewed at every check while fenced, and must outlast the slowest of them, or
# writes go through in between. A check takes up to 8.5 s: every lookup and every peer that
# times out, then a Kvrocks that needs its whole CLI_TIMEOUT_SECONDS to give its role, and
# again to take the pause. A long pause costs nothing when the cluster follows this pod
# again, since it is then lifted at once. If this container dies for good, writes come
# back on their own when it runs out.
FENCE_PAUSE_MS=10000

# What this sidecar knows outlives it, in $FENCE_STATE_DIR and $WRITE_HOLDS_DIR on the
# `tmp` volume: a sidecar that restarts on an isolated master must pause it again, not take
# it for a master nobody followed. Except for the peer addresses, it is only worth anything
# for the Kvrocks process that had the clients: kvrocks-start.sh deletes it before Kvrocks
# starts. This sidecar starts first, so it only reads it back once Kvrocks gives its role,
# after that cleanup.
#
# Left open: a sidecar that is down while this same Kvrocks process is demoted, then
# promoted again, reads back a confirmation from before the demotion. It then pauses the
# new master until a majority follows it.
fenced=no
# When the cluster last followed this pod as master; empty if never since it became one.
last_confirmed_ms=""
recalled=no

remember() {
  mkdir -p "$FENCE_STATE_DIR"
  printf '%s\n' "$last_confirmed_ms" >"$FENCE_STATE_DIR/.confirmed"
  mv "$FENCE_STATE_DIR/.confirmed" "$FENCE_STATE_DIR/confirmed"
}

forget() {
  rm -f "$FENCE_STATE_DIR/confirmed"
}

# Reads back what a former run of this sidecar knew. Fenced is the pause it noted down.
recall() {
  local confirmed
  recalled=yes
  confirmed=$(cat "$FENCE_STATE_DIR/confirmed" 2>/dev/null)
  case "$confirmed" in
    "" | *[!0-9]*) ;;
    *) last_confirmed_ms=$confirmed ;;
  esac
  if [ -f "$WRITE_HOLDS_DIR/fencing" ]; then
    fenced=yes
  fi
}
# "<fqdn> <address>" of each peer, as last resolved. The peers are reached by address: if
# cluster DNS goes down, a healthy master must still see its Sentinels, or it would fence
# itself while nothing else is wrong. The addresses are kept in $FENCE_STATE_DIR/peers for a
# sidecar that restarts during the outage; kvrocks-start.sh leaves them, they do not depend
# on the Kvrocks process. An address that went to another pod since confirms nothing:
# followers() only counts a Sentinel that names this pod and a replica that follows it by
# name, and asks each address once.
peer_addresses=$(cat "$FENCE_STATE_DIR/peers" 2>/dev/null)

resolve() { # $1: hostname. Prints its address, or nothing.
  timeout "$PROBE_TIMEOUT_SECONDS" getent hosts "$1" 2>/dev/null | awk 'NR == 1 { print $1 }'
}

# Whether $1 and $2 hold the same lines, in any order. In the shell itself: it runs at every
# check.
same_lines() {
  local line IFS='
'
  [ "${#1}" -eq "${#2}" ] || return 1
  for line in $1; do
    case "
$2
" in
      *"
$line
"*) ;;
      *) return 1 ;;
    esac
  done
}

# Keeps the last address of a peer that no longer resolves. All are looked up at the same
# time: during a DNS outage each lookup costs a full timeout, and one after the other they
# would slow the checks down with every pod added. They answer in any order, and the file is
# only written when an address changes.
refresh_peer_addresses() {
  local fqdn resolved
  resolved=$(
    for fqdn in $(peer_fqdns); do
      (
        address=$(resolve "$fqdn")
        if [ -z "$address" ]; then
          address=$(printf '%s\n' "$peer_addresses" | awk -v fqdn="$fqdn" '$1 == fqdn { print $2 }')
        fi
        [ -z "$address" ] || printf '%s %s\n' "$fqdn" "$address"
      ) &
    done
    wait
  )
  same_lines "$resolved" "$peer_addresses" && return 0
  peer_addresses=$resolved
  mkdir -p "$FENCE_STATE_DIR"
  printf '%s\n' "$peer_addresses" >"$FENCE_STATE_DIR/.peers"
  mv "$FENCE_STATE_DIR/.peers" "$FENCE_STATE_DIR/peers"
}

# One line per Sentinel that names this pod as master ("sentinel"), and per replica with a
# live link to it ("replica"), counting this pod's own Sentinel. All are asked at the same
# time: during a partition, each unreachable one costs a full timeout.
followers() {
  local address
  (
    CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
    [ "$(sentinel_master localhost)" = "$(self_fqdn)" ] && echo sentinel
  ) &
  for address in $(printf '%s' "$peer_addresses" | awk '!seen[$2]++ { print $2 }'); do
    (
      CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
      [ "$(sentinel_master "$address")" = "$(self_fqdn)" ] && echo sentinel
    ) &
    (
      CLI_TIMEOUT_SECONDS=$PROBE_TIMEOUT_SECONDS
      info=$(kv_cli "$address" info replication | tr -d '\r')
      printf '%s\n' "$info" | grep -q -x "master_host:$(self_fqdn)" &&
        printf '%s\n' "$info" | grep -q -x "master_link_status:up" &&
        echo replica
    ) &
  done
  wait
}

# What the last check found, for the log line that tells why writes were paused.
sentinels_naming=0
replicas_following=0

# A majority of Sentinels names this pod, or a majority of pods replicates from it.
is_followed() {
  local answers
  answers=$(followers)
  sentinels_naming=$(printf '%s\n' "$answers" | grep -c -x sentinel || true)
  replicas_following=$(printf '%s\n' "$answers" | grep -c -x replica || true)
  [ "$sentinels_naming" -ge "$SENTINEL_MAJORITY" ] ||
    [ "$replicas_following" -ge $((SENTINEL_MAJORITY - 1)) ]
}

fence() {
  local reply
  reply=$(hold_writes fencing "$FENCE_PAUSE_MS")
  # redis-cli exits 0 on an error reply: only the reply tells a refused pause, from a
  # Kvrocks without CLIENT PAUSE WRITE for instance. No reply at all is a Kvrocks that does
  # not answer, which may have paused anyway. Either way, the next check pauses again.
  if [ -n "$reply" ] && [ "$reply" != OK ]; then
    log "WARNING: neither a majority of Sentinels nor of replicas follows this pod, and Kvrocks refused to pause writes: $reply"
    return 0
  fi
  if [ "$fenced" = no ]; then
    log "writes paused: $sentinels_naming of $KVROCKS_REPLICAS Sentinels name this pod as master and $replicas_following of $((KVROCKS_REPLICAS - 1)) replicas follow it, a majority of neither"
    fenced=yes
  fi
}

# A master nobody confirmed is never paused. That is right for a replica being promoted,
# which the cluster follows within seconds, but a fence whose probes never get an answer in
# time, under a CPU limit for one, stays so for good and lets an isolated master take writes:
# that is said once per mandate, and so is the confirmation that ends it.
unconfirmed_since_ms=""
unarmed_told=no

tell_if_not_armed() {
  [ "$unarmed_told" = no ] || return 0
  if [ -z "$unconfirmed_since_ms" ]; then
    unconfirmed_since_ms=$(now_ms)
    return 0
  fi
  [ $(($(now_ms) - unconfirmed_since_ms)) -ge "$FENCE_AFTER_MS" ] || return 0
  unarmed_told=yes
  log "WARNING: the fence is not armed: this pod is master, but $sentinels_naming of $KVROCKS_REPLICAS Sentinels name it and $replicas_following of $((KVROCKS_REPLICAS - 1)) replicas follow it, a majority of neither, so its writes will not be paused if it is cut off. Probes that do not answer within ${PROBE_TIMEOUT_SECONDS}s, under a CPU limit on this container for one, keep it so"
}

tell_armed() {
  if [ "$unarmed_told" = yes ]; then
    log "the fence is armed: the cluster follows this pod as master"
  fi
  unconfirmed_since_ms=""
  unarmed_told=no
}

unfence() { # $1: why
  local holder status=0
  [ "$fenced" = yes ] || return 0
  fenced=no
  holder=$(release_hold fencing) || status=$?
  case "$status" in
    0) log "$1: writes resumed" ;;
    2) log "WARNING: $1, but Kvrocks did not pause writes again for the $holder, which holds them: writes may go through" ;;
    *) log "$1: writes stay paused, the $holder still holds them" ;;
  esac
}

while true; do
  sleep "$CHECK_INTERVAL_SECONDS"
  refresh_peer_addresses
  role=$(kv_role localhost)
  if [ "$recalled" = no ] && [ "$role" != unknown ]; then
    recall
  fi
  case "$role" in
    slave)
      last_confirmed_ms=""
      unconfirmed_since_ms=""
      unarmed_told=no
      forget
      unfence "this pod is no longer master"
      continue
      ;;
    unknown)
      # No answer is not a demotion: a fenced master stays fenced.
      if [ "$fenced" = yes ]; then
        fence
      fi
      continue
      ;;
  esac
  if is_followed; then
    last_confirmed_ms=$(now_ms)
    remember
    tell_armed
    unfence "the cluster follows this pod as master again"
    continue
  fi
  if [ -z "$last_confirmed_ms" ]; then
    tell_if_not_armed
    continue
  fi
  if [ $(($(now_ms) - last_confirmed_ms)) -ge "$FENCE_AFTER_MS" ]; then
    fence
  fi
done
