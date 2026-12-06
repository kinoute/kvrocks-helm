# image: kvrocks
# The password file the init container writes for the exporter of kv-0.

write_file() { # Sets STATUS; the output goes to $WORLD/out.
  STATUS=0
  mkdir -p "$WORLD/auth"
  KVROCKS_ADDR=redis://localhost:6379 METRICS_AUTH_FILE="$WORLD/auth/passwords.json" \
    timeout 30 /scripts/metrics-auth.sh >"$WORLD/out" 2>&1 || STATUS=$?
}

# Every character a URL would choke on, which the file carries as is.
test_the_file_names_the_kvrocks_of_the_pod_with_its_password() {
  KVROCKS_PASSWORD='p#ss%w&rd@:/' write_file
  assert_eq 0 "$STATUS" "exit status ($(cat "$WORLD/out"))"
  assert_eq '{"redis://localhost:6379":"p#ss%w&rd@:/"}' "$(cat "$WORLD/auth/passwords.json")" "file"
  assert_eq 600 "$(stat -c %a "$WORLD/auth/passwords.json")" "mode"
}

test_an_empty_password_writes_no_file() {
  KVROCKS_PASSWORD="" write_file
  [ "$STATUS" -ne 0 ] || fail "it must fail: $(cat "$WORLD/out")"
  grep -q "the password is empty" "$WORLD/out" || fail "expected the reason, got: $(cat "$WORLD/out")"
  [ -z "$(ls -A "$WORLD/auth")" ] || fail "no file may be written: $(ls -A "$WORLD/auth")"
}

test_a_password_with_a_control_character_writes_no_file() {
  KVROCKS_PASSWORD="$(printf 'pass\001word')" write_file
  [ "$STATUS" -ne 0 ] || fail "it must fail: $(cat "$WORLD/out")"
  grep -q "control character" "$WORLD/out" || fail "expected the reason, got: $(cat "$WORLD/out")"
  [ -z "$(ls -A "$WORLD/auth")" ] || fail "no file may be written: $(ls -A "$WORLD/auth")"
}
