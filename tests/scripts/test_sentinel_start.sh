# image: sentinel
# The configuration the Sentinel of kv-0 starts with. The fake redis-sentinel prints it.

start() { # Sets STATUS; the output, the configuration on success, goes to $WORLD/out.
  STATUS=0
  SENTINEL_QUORUM=2 SENTINEL_DOWN_AFTER_MS=5000 SENTINEL_PARALLEL_SYNCS=1 \
    timeout 30 /scripts/sentinel-start.sh >"$WORLD/out" 2>&1 || STATUS=$?
}

clean_volume() {
  rm -rf /var/lib/kvrocks/sentinel
}

test_an_empty_password_keeps_sentinel_from_starting() {
  clean_volume
  kvrocks_master localhost
  KVROCKS_PASSWORD="" start
  [ "$STATUS" -ne 0 ] || fail "it must not start: $(cat "$WORLD/out")"
  grep -q "the password is empty" "$WORLD/out" || fail "expected the reason, got: $(cat "$WORLD/out")"
  [ ! -e /var/lib/kvrocks/sentinel/sentinel.conf ] || fail "no config may be written"
}

test_a_password_with_a_space_keeps_sentinel_from_starting() {
  clean_volume
  kvrocks_master localhost
  KVROCKS_PASSWORD="two words" start
  [ "$STATUS" -ne 0 ] || fail "it must not start: $(cat "$WORLD/out")"
  grep -q "must not contain whitespace" "$WORLD/out" || fail "expected the reason, got: $(cat "$WORLD/out")"
}

test_sentinel_always_asks_for_the_password() {
  clean_volume
  kvrocks_master localhost
  start
  assert_eq 0 "$STATUS" "exit status"
  grep -qx 'requirepass "test-password"' "$WORLD/out" || fail "no requirepass in: $(cat "$WORLD/out")"
  grep -qx 'sentinel sentinel-pass "test-password"' "$WORLD/out" || fail "no sentinel-pass in: $(cat "$WORLD/out")"
  grep -qx 'sentinel auth-pass kvrocks "test-password"' "$WORLD/out" || fail "no auth-pass in: $(cat "$WORLD/out")"
}
