#!/usr/bin/env bash
# Run the full test suite, but fail fast with evidence if it goes silent.
#
# Background: several CI runs froze mid-Test — the log stopped growing for
# 50+ minutes with zero failures, until the 90-minute job cap cancelled the
# run. Static audit found bounded waits everywhere it looked, so the freeze
# could not be attributed without a stack sample of the frozen process.
# This wrapper watches the test log; after 10 minutes without new output it
# samples the test processes, prints the stacks into the CI log, and fails
# the step instead of burning the whole job timeout in silence.
set -u

LOG="$(mktemp -t coda-test-log)"
SILENCE_LIMIT=600

# Swift Testing's audio suites share CoreAudio process state. Run the complete
# test product serially so a suite cannot tear down an AVAudioEngine while
# another suite is starting one.
swift test --parallel --num-workers 1 >"$LOG" 2>&1 &
TEST_PID=$!

# Stream the log so the CI page still shows live progress.
tail -f "$LOG" &
TAIL_PID=$!

cleanup() {
    kill "$TAIL_PID" 2>/dev/null
}
trap cleanup EXIT

last_size=0
last_change=$(date +%s)

while kill -0 "$TEST_PID" 2>/dev/null; do
    sleep 30
    size=$(stat -f%z "$LOG" 2>/dev/null || echo 0)
    now=$(date +%s)
    if [ "$size" != "$last_size" ]; then
        last_size=$size
        last_change=$now
    fi
    if [ $((now - last_change)) -ge "$SILENCE_LIMIT" ]; then
        echo "::error::swift test produced no output for ${SILENCE_LIMIT}s; sampling test processes before failing"
        echo "=== process list (test-related) ==="
        ps -axo pid,ppid,etime,command | grep -iE "xctest|swift-test|CodaCoreTests|swiftpm" | grep -v grep || true
        for pid in $(pgrep -f "CodaCoreTests|xctest|swift-test" | head -5); do
            echo "=== sample pid $pid ==="
            sample "$pid" 3 2>&1 | head -250 || true
        done
        echo "=== last 50 log lines ==="
        tail -50 "$LOG" || true
        kill -9 "$TEST_PID" 2>/dev/null
        pkill -9 -f "CodaCoreTests|xctest" 2>/dev/null
        exit 1
    fi
done

wait "$TEST_PID"
exit $?
