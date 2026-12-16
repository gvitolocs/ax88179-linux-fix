#!/usr/bin/env bash
set -euo pipefail

# Hermetic unit tests for scripts/nespc-nic-watchdog verifying the exact safety
# and liveness properties proved in spec/NicWatchdog.tla.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WATCHDOG="${REPO_ROOT}/scripts/nespc-nic-watchdog"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

PASS=0
FAIL=0

assert_eq() {
  local desc="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    echo "  PASS: ${desc} (${got})"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: ${desc} (got='${got}', want='${want}')" >&2
    FAIL=$((FAIL + 1))
  fi
}

make_env() {
  local case_dir="${TMPDIR}/$1"
  mkdir -p "${case_dir}/state"
  export WATCHDOG_CONFIG="/dev/null"
  export STATE_DIR="${case_dir}/state"
  export LOG_FILE="${case_dir}/watchdog.log"
  export IFACE="enxtest0"
  export TARGETS="192.168.178.1 192.168.178.46"
  export FAIL_THRESHOLD=3
  export MIN_UPTIME_SEC=600
  export REBOOT_COOLDOWN_SEC=1800
  export POST_RESET_SETTLE_SEC=15
  export EVENTS_FILE="${case_dir}/events.log"
  : > "$EVENTS_FILE"
  export LEVEL1_CMD="echo LEVEL1 >> '${EVENTS_FILE}'"
  export LEVEL2_CMD="echo LEVEL2 >> '${EVENTS_FILE}'"
  export REBOOT_CMD="echo REBOOT >> '${EVENTS_FILE}'"
}

echo "=== Test 1: Single-peer outage never triggers reset ==="
make_env t1
PROBE_BIN="${TMPDIR}/t1/probe.sh"
cat > "$PROBE_BIN" <<'EOF'
#!/usr/bin/env bash
# Target 1 fails, Target 2 succeeds -> dual-target probe MUST succeed
[[ "$1" == "192.168.178.46" ]]
EOF
chmod +x "$PROBE_BIN"
export PROBE_CMD="$PROBE_BIN"
export NOW_EPOCH_CMD="echo 10000"
export UPTIME_SEC_CMD="echo 3600"
for _ in 1 2 3 4 5; do "$WATCHDOG"; done
assert_eq "fail-streak stays 0" "$(cat "${STATE_DIR}/fail-streak")" "0"
assert_eq "no recovery actions triggered" "$(wc -l < "$EVENTS_FILE" | tr -d ' ')" "0"

echo "=== Test 2: Strict L1 -> L2 -> L3 escalation & post-reset settle window ==="
make_env t2
PROBE_BIN="${TMPDIR}/t2/probe.sh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$PROBE_BIN"
chmod +x "$PROBE_BIN"
export PROBE_CMD="$PROBE_BIN"
export UPTIME_SEC_CMD="echo 3600"

# 3 misses -> Level 1
export NOW_EPOCH_CMD="echo 10000"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 10030"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 10060"; "$WATCHDOG"
assert_eq "L1 fired after 3rd miss" "$(tr '\n' ',' < "$EVENTS_FILE")" "LEVEL1,"
assert_eq "level-tried is 1" "$(cat "${STATE_DIR}/level-tried")" "1"

# Immediate tick within POST_RESET_SETTLE_SEC (10065 - 10060 = 5 < 15) must be skipped
export NOW_EPOCH_CMD="echo 10065"; "$WATCHDOG"
assert_eq "settle window prevented streak increment" "$(cat "${STATE_DIR}/fail-streak")" "0"

# 3 more misses after settle -> Level 2
export NOW_EPOCH_CMD="echo 10090"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 10120"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 10150"; "$WATCHDOG"
assert_eq "L2 fired after L1 failed" "$(tr '\n' ',' < "$EVENTS_FILE")" "LEVEL1,LEVEL2,"
assert_eq "level-tried is 2" "$(cat "${STATE_DIR}/level-tried")" "2"

# 3 more misses after L2 -> Level 3 reboot
export NOW_EPOCH_CMD="echo 10180"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 10210"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 10240"; "$WATCHDOG"
assert_eq "L3 reboot fired after L2 failed" "$(tr '\n' ',' < "$EVENTS_FILE")" "LEVEL1,LEVEL2,REBOOT,"
assert_eq "last-reboot persisted" "$(cat "${STATE_DIR}/last-reboot")" "10240"

echo "=== Test 3: Anti-boot-loop early-boot uptime guard ==="
make_env t3
PROBE_BIN="${TMPDIR}/t3/probe.sh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$PROBE_BIN"
chmod +x "$PROBE_BIN"
export PROBE_CMD="$PROBE_BIN"
echo 2 > "${STATE_DIR}/level-tried"
echo 2 > "${STATE_DIR}/fail-streak"
export NOW_EPOCH_CMD="echo 20000"
export UPTIME_SEC_CMD="echo 120" # < 600s MIN_UPTIME_SEC
"$WATCHDOG"
assert_eq "early-boot guard blocked reboot" "$(wc -l < "$EVENTS_FILE" | tr -d ' ')" "0"

echo "=== Test 4: Anti-boot-loop persisted reboot cooldown guard ==="
make_env t4
PROBE_BIN="${TMPDIR}/t4/probe.sh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$PROBE_BIN"
chmod +x "$PROBE_BIN"
export PROBE_CMD="$PROBE_BIN"
echo 2 > "${STATE_DIR}/level-tried"
echo 2 > "${STATE_DIR}/fail-streak"
echo 19500 > "${STATE_DIR}/last-reboot" # only 500s ago (< 1800s cooldown)
export NOW_EPOCH_CMD="echo 20000"
export UPTIME_SEC_CMD="echo 900"
"$WATCHDOG"
assert_eq "cooldown guard blocked reboot" "$(wc -l < "$EVENTS_FILE" | tr -d ' ')" "0"

# Advance past cooldown (19500 + 1800 = 21300) -> now reboot allowed
echo 2 > "${STATE_DIR}/fail-streak"
export NOW_EPOCH_CMD="echo 21400"
"$WATCHDOG"
assert_eq "reboot allowed after cooldown expired" "$(tr '\n' ',' < "$EVENTS_FILE")" "REBOOT,"

echo "=== Test 5: Recovery after Level 1 resets streak and level ==="
make_env t5
PROBE_BIN="${TMPDIR}/t5/probe.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$PROBE_BIN"
chmod +x "$PROBE_BIN"
export PROBE_CMD="$PROBE_BIN"
echo 1 > "${STATE_DIR}/level-tried"
echo 2 > "${STATE_DIR}/fail-streak"
export NOW_EPOCH_CMD="echo 30000"
export UPTIME_SEC_CMD="echo 3600"
"$WATCHDOG"
assert_eq "fail-streak reset to 0" "$(cat "${STATE_DIR}/fail-streak")" "0"
assert_eq "level-tried reset to 0" "$(cat "${STATE_DIR}/level-tried")" "0"

echo
echo "Summary: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
