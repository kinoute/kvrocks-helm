#!/bin/sh
# Init container that writes the password file of the exporter.
#
# The exporter also serves /scrape?target=, and sends a password given in KVROCKS_PASSWORD to
# whichever target it is asked to scrape. A password file, read only without that variable,
# maps each address to its password: this one names the Kvrocks of this pod alone, keyed by
# the exact value of KVROCKS_ADDR, so any other target gets no password at all.
set -eu
SCRIPT_NAME=metrics-auth
# shellcheck source=common.sh
. /scripts/common.sh
require_password
# require_password already rules out the quotes and backslashes JSON would need escaped.
case "$KVROCKS_PASSWORD" in
  *[[:cntrl:]]*) log "ERROR: the password holds a control character, which the password file of the exporter cannot carry"; exit 1 ;;
esac

umask 077
printf '{"%s":"%s"}\n' "$KVROCKS_ADDR" "$KVROCKS_PASSWORD" >"$METRICS_AUTH_FILE.tmp"
mv "$METRICS_AUTH_FILE.tmp" "$METRICS_AUTH_FILE"
