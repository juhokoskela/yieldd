#!/bin/bash
set -euo pipefail

fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cp "$1/run.sh" "$1/run-helper.sh.template" "$fixture"
cd "$fixture"
mkdir bin .yieldd-runner
cat > bin/Runner.Listener <<'SH'
#!/bin/bash
[[ "$1" == run && "$ACTIONS_RUNNER_INPUT_JITCONFIG" == fixture ]] || exit 99
echo run >> attempts
if [[ $(wc -l < attempts) -eq 1 ]]; then
    if [[ "$YIELDD_TEST_PICKUP" == before-exit ]]; then touch .yieldd-runner/job-started; fi
    exit "$YIELDD_TEST_FIRST_STATUS"
fi
exit 0
SH
cat > safe_sleep.sh <<'SH'
#!/bin/bash
printf '%s' "$1" >> sleeps
if [[ "$1" == 1 ]]; then touch update.finished; fi
if [[ "$1" == 5 && "$YIELDD_TEST_PICKUP" == during-backoff ]]; then touch .yieldd-runner/job-started; fi
SH
chmod +x bin/Runner.Listener safe_sleep.sh

check() {
    local first_status=$1 pickup=$2 expected=$3 expected_attempts=$4 wait_seconds=${5:-}
    local actual=0 attempts
    rm -f .yieldd-runner/job-started
    : > attempts
    : > sleeps
    env -i PATH=/usr/bin:/bin HOME="$fixture" RUNNER_ALLOW_RUNASROOT=1 ACTIONS_RUNNER_INPUT_JITCONFIG=fixture \
        RUNNER_MANUALLY_TRAP_SIG="$manual_trap" YIELDD_TEST_FIRST_STATUS="$first_status" \
        YIELDD_TEST_PICKUP="$pickup" ./run.sh > launcher.log 2>&1 || actual=$?
    attempts=$(wc -l < attempts)
    if (( actual != expected || attempts != expected_attempts )) ||
        [[ $(<sleeps) != "$wait_seconds" || -f update.finished ]]; then
        cat launcher.log >&2
        echo "Listener $first_status ($pickup, manual trap $manual_trap) produced launcher exit $actual, attempts $attempts, waits $(<sleeps)" >&2
        exit 1
    fi
}

for manual_trap in '' 1; do
    for status in 0 1 5 7 42 130; do check "$status" before-exit "$status" 1; done
    check 2 idle 0 2 5
    check 2 before-exit 2 1
    check 2 during-backoff 2 1 5
    for status in 3 4; do
        check "$status" idle 0 2 1
        check "$status" before-exit 0 2 1
    done
done
