#!/usr/bin/env bash
# Runs the whole example with one command: starts the mock SMSC, waits for it to
# listen, then starts the balance-enquiry service. Ctrl-C stops both.
#
# Prefer two terminals if you want to watch both sides — see README.md.
set -euo pipefail
cd "$(dirname "$0")"

MOCK_LOG=$(mktemp -t mock-smsc)

cleanup() {
    kill "${MOCK_PID:-}" "${TAIL_PID:-}" 2>/dev/null || true
    # The Gradle wrapper forks the JVM, so kill the app itself too.
    pkill -f MockSmsc 2>/dev/null || true
}
trap cleanup EXIT INT TERM

echo "==> starting the mock SMSC (log: $MOCK_LOG)"
# Tee'd, not hidden: since the short code replies over SMPP, the mock's own lines are
# half the story — you want to see the reply arriving at the carrier and the delivery
# receipt going back out, interleaved with the service's log.
(cd mock-smsc && ./gradlew --quiet --console=plain run --args="steady 2775") >"$MOCK_LOG" 2>&1 &
MOCK_PID=$!
tail -f "$MOCK_LOG" 2>/dev/null | grep --line-buffered -E "^\[mock-smsc\]" &
TAIL_PID=$!

until grep -q "listening on port" "$MOCK_LOG" 2>/dev/null; do
    if ! kill -0 "$MOCK_PID" 2>/dev/null; then
        echo "==> the mock SMSC failed to start:" && cat "$MOCK_LOG" && exit 1
    fi
    sleep 1
done
echo "==> mock SMSC is listening on localhost:2775 (short code 1200)"

echo "==> starting the balance-enquiry service"
cd balance_enquiry && bal run
