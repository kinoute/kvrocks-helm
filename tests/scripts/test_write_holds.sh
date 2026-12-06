# image: kvrocks
# The holds the handover and the fencing sidecar keep on the writes of the local Kvrocks.

. /scripts/common.sh

pausable() {
  reply localhost:6379 "client pause" "OK"
  reply localhost:6379 "client unpause" "OK"
}

test_releasing_the_last_hold_resumes_writes() {
  pausable
  held_by fencing 60000
  STATUS=0
  holder=$(release_hold fencing) || STATUS=$?
  assert_eq 0 "$STATUS" "status"
  assert_eq "" "$holder" "holder"
  assert_called "localhost:6379 client unpause"
  [ ! -e "$WRITE_HOLDS_DIR/fencing" ] || fail "the hold is still noted down"
}

test_a_hold_still_running_keeps_writes_paused() {
  pausable
  held_by fencing 60000
  held_by handover 60000
  STATUS=0
  holder=$(release_hold fencing) || STATUS=$?
  assert_eq 1 "$STATUS" "status"
  assert_eq "handover" "$holder" "holder"
  assert_not_called "localhost:6379 client unpause"
}

# The handover pauses between the check for other holds and CLIENT UNPAUSE, which lifts its
# pause too.
test_a_hold_taken_while_another_is_released_is_put_back() {
  pausable
  handler localhost:6379 "client unpause" <<'HANDLER'
echo "$(($(date +%s%3N) + 60000))" >"$WRITE_HOLDS_DIR/handover"
echo OK
HANDLER
  held_by fencing 60000
  STATUS=0
  holder=$(release_hold fencing) || STATUS=$?
  assert_eq 1 "$STATUS" "status"
  assert_eq "handover" "$holder" "holder"
  last=$(calls | grep -F 'localhost:6379 client' | tail -n 1)
  case "$last" in
    "localhost:6379 client pause "*" write") ;;
    *) fail "writes were not paused again after the unpause; calls were:
$(calls | sed 's/^/      /')" ;;
  esac
  lasts=$(printf '%s\n' "$last" | awk '{ print $4 }')
  [ "$lasts" -gt 50000 ] && [ "$lasts" -le 60000 ] ||
    fail "the pause should last what is left of the handover's, about 60000 ms: $lasts"
}

# Kvrocks may refuse the pause put back after the unpause: writes then go through.
test_a_hold_that_could_not_be_put_back_is_told_apart() {
  repause_refused_while_held_by handover
  held_by fencing 60000
  STATUS=0
  holder=$(release_hold fencing) || STATUS=$?
  assert_eq 2 "$STATUS" "status"
  assert_eq "handover" "$holder" "holder"
}
