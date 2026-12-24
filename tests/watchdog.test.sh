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
  export BOOT_WAIT_SEC=0
  export NO_DRIVER_RETRY_SEC=300
  export ALERT_CMD=""
  # Default the device to "absent" so the periodic path is hermetic even on a
  # host that has a real 0b95:1790 adapter plugged in. Individual cases override.
  export USB_SYSFS_DIR_CMD="true"
  export DRIVER_NAME_CMD="echo none"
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

# --- Helpers for the boot / no-driver / alert cases ---------------------------
# Run the watchdog without tripping the suite's `set -e`; result in $RC.
run_watchdog() {
  set +e
  "$WATCHDOG" "$@" >/dev/null 2>&1
  RC=$?
  set -e
}
# "yes" when the literal $1 appears in the current case's LOG_FILE.
log_has() {
  if grep -qF -- "$1" "$LOG_FILE" 2>/dev/null; then echo yes; else echo no; fi
}
# Number of lines in file $1 containing the literal $2.
count_in() {
  grep -cF -- "$2" "$1" 2>/dev/null || true
}

echo "=== Test B1: --boot with an interface already bound ==="
make_env b1
DEV="${TMPDIR}/b1/dev/2-3"; mkdir -p "${DEV}/2-3:1.0/net/enxfake"
export IFACE=""
export USB_SYSFS_DIR_CMD="echo '${DEV}'"
export DRIVER_NAME_CMD="echo cdc_ncm"
run_watchdog --boot
assert_eq "boot exits 0" "$RC" "0"
assert_eq "logs BOOT_OK" "$(log_has 'BOOT_OK: iface=enxfake driver=cdc_ncm')" "yes"
assert_eq "Level 1 hook not called" "$(wc -l < "$EVENTS_FILE" | tr -d ' ')" "0"

echo "=== Test B2: --boot, no iface then Level 1 heals -> BOOT_RECOVERED ==="
make_env b2
DEV="${TMPDIR}/b2/dev/2-3"; mkdir -p "$DEV"
export IFACE=""
export BOOT_WAIT_SEC=1
export POST_RESET_SETTLE_SEC=3
export DRIVER_NAME_CMD="echo cdc_ncm"
export USB_SYSFS_DIR_CMD="echo '${DEV}'"
export LEVEL1_CMD="echo LEVEL1 >> '${EVENTS_FILE}'; mkdir -p '${DEV}/2-3:1.0/net/enxfake'"
run_watchdog --boot
assert_eq "boot exits 0" "$RC" "0"
assert_eq "logs BOOT_NO_IFACE" "$(log_has "BOOT_NO_IFACE: no driver bound to ${DEV}")" "yes"
assert_eq "logs BOOT_RECOVERED" "$(log_has 'BOOT_RECOVERED: iface=enxfake driver=cdc_ncm')" "yes"
assert_eq "fail-streak untouched" "$([[ -e "${STATE_DIR}/fail-streak" ]] && echo yes || echo no)" "no"
assert_eq "level-tried untouched" "$([[ -e "${STATE_DIR}/level-tried" ]] && echo yes || echo no)" "no"

echo "=== Test B3: --boot, still no iface after Level 1 -> BOOT_FAILED ==="
make_env b3
DEV="${TMPDIR}/b3/dev/2-3"; mkdir -p "$DEV"
export IFACE=""
export BOOT_WAIT_SEC=1
export POST_RESET_SETTLE_SEC=1
export USB_SYSFS_DIR_CMD="echo '${DEV}'"
run_watchdog --boot
assert_eq "boot exits 0" "$RC" "0"
assert_eq "logs BOOT_FAILED" "$(log_has 'BOOT_FAILED: still no interface after Level 1')" "yes"
assert_eq "no REBOOT in events" "$(count_in "$EVENTS_FILE" 'REBOOT')" "0"

echo "=== Test B4: --boot with the device absent from the bus ==="
make_env b4
export IFACE=""
export USB_SYSFS_DIR_CMD="false"
run_watchdog --boot
assert_eq "boot exits 0" "$RC" "0"
assert_eq "logs BOOT_NO_DEVICE" "$(log_has 'BOOT_NO_DEVICE')" "yes"
assert_eq "Level 1 hook not called" "$(wc -l < "$EVENTS_FILE" | tr -d ' ')" "0"

# Failing LAN probe used by the periodic no-driver cases.
FAILPROBE="${TMPDIR}/failprobe.sh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$FAILPROBE"; chmod +x "$FAILPROBE"
OKPROBE="${TMPDIR}/okprobe.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$OKPROBE"; chmod +x "$OKPROBE"

echo "=== Test B5: periodic, device present & no iface -> skip reboot (Level 3) ==="
make_env b5
DEV="${TMPDIR}/b5/dev/2-3"; mkdir -p "$DEV"
export IFACE=""
export PROBE_CMD="$FAILPROBE"
export USB_SYSFS_DIR_CMD="echo '${DEV}'"
export NOW_EPOCH_CMD="echo 50000"
export UPTIME_SEC_CMD="echo 3600"   # uptime allows a reboot...
echo 2 > "${STATE_DIR}/level-tried"
echo 3 > "${STATE_DIR}/fail-streak"
"$WATCHDOG"
assert_eq "logs LEVEL3_SKIPPED_NO_DRIVER" "$(log_has 'LEVEL3_SKIPPED_NO_DRIVER: device present, no interface; a reboot cannot load a missing driver')" "yes"
assert_eq "reboot hook not called" "$(grep -c REBOOT "$EVENTS_FILE" 2>/dev/null || true)" "0"
assert_eq "last-reboot not written" "$([[ -e "${STATE_DIR}/last-reboot" ]] && echo yes || echo no)" "no"

echo "=== Test B6: no-driver Level 1 retry throttled by NO_DRIVER_RETRY_SEC ==="
make_env b6
DEV="${TMPDIR}/b6/dev/2-3"; mkdir -p "$DEV"
export IFACE=""
export PROBE_CMD="$FAILPROBE"
export USB_SYSFS_DIR_CMD="echo '${DEV}'"
export NO_DRIVER_RETRY_SEC=300
export UPTIME_SEC_CMD="echo 3600"
echo 2 > "${STATE_DIR}/level-tried"
echo 3 > "${STATE_DIR}/fail-streak"
export NOW_EPOCH_CMD="echo 100000"; "$WATCHDOG"   # retry runs Level 1
export NOW_EPOCH_CMD="echo 100100"; "$WATCHDOG"   # 100s < 300s -> throttled
assert_eq "Level 1 ran once in 100s" "$(tr '\n' ',' < "$EVENTS_FILE")" "LEVEL1,"
export NOW_EPOCH_CMD="echo 100500"; "$WATCHDOG"   # 500s >= 300s -> runs again
assert_eq "Level 1 ran again after 300s" "$(tr '\n' ',' < "$EVENTS_FILE")" "LEVEL1,LEVEL1,"

echo "=== Test B7: periodic, iface present & probes fail -> Level 3 still reboots ==="
make_env b7
DEV="${TMPDIR}/b7/dev/2-3"; mkdir -p "${DEV}/2-3:1.0/net/enxfake"
export IFACE=""
export PROBE_CMD="$FAILPROBE"
export USB_SYSFS_DIR_CMD="echo '${DEV}'"
export DRIVER_NAME_CMD="echo ax_usb_nic"
export NOW_EPOCH_CMD="echo 200000"
export UPTIME_SEC_CMD="echo 3600"
echo 2 > "${STATE_DIR}/level-tried"
echo 3 > "${STATE_DIR}/fail-streak"
"$WATCHDOG"
assert_eq "Level 3 reboot fired" "$(tr '\n' ',' < "$EVENTS_FILE")" "REBOOT,"
assert_eq "last-reboot persisted" "$(cat "${STATE_DIR}/last-reboot")" "200000"

echo "=== Test B8: ALERT_CMD report hook ==="
ALERT_FILE="${TMPDIR}/b8a/alerts.log"; mkdir -p "${TMPDIR}/b8a"; : > "$ALERT_FILE"
ALERT_STUB="${TMPDIR}/b8a/alertstub"
cat > "$ALERT_STUB" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$ALERT_FILE"
EOF
chmod +x "$ALERT_STUB"
make_env b8a
export ALERT_CMD="$ALERT_STUB"
export DRIVER_NAME_CMD="echo ax_usb_nic"
export UPTIME_SEC_CMD="echo 3600"
export PROBE_CMD="$FAILPROBE"
DEVP="${TMPDIR}/b8a/dev_present/2-3"; mkdir -p "${DEVP}/2-3:1.0/net/enxfake"
DEVA="${TMPDIR}/b8a/dev_absent/2-3"; mkdir -p "$DEVA"
export IFACE=""
# Full escalation to L1/L2/L3 (interface present, so the no-driver skip is not taken)
export USB_SYSFS_DIR_CMD="echo '${DEVP}'"
export NOW_EPOCH_CMD="echo 100000"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 100030"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 100060"; "$WATCHDOG"   # ESCALATE_L1
export NOW_EPOCH_CMD="echo 100100"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 100130"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 100160"; "$WATCHDOG"   # ESCALATE_L2
export NOW_EPOCH_CMD="echo 100200"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 100230"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 100260"; "$WATCHDOG"   # ESCALATE_L3_REBOOT
# RECOVERED with a streak >= FAIL_THRESHOLD
export PROBE_CMD="$OKPROBE"
echo 3 > "${STATE_DIR}/fail-streak"
echo 2 > "${STATE_DIR}/level-tried"
export NOW_EPOCH_CMD="echo 100320"; "$WATCHDOG"
# LEVEL3_SKIPPED_NO_DRIVER: two runs within NO_DRIVER_RETRY_SEC -> alert once
export PROBE_CMD="$FAILPROBE"
export USB_SYSFS_DIR_CMD="echo '${DEVA}'"
export NO_DRIVER_RETRY_SEC=300
echo 2 > "${STATE_DIR}/level-tried"
echo 3 > "${STATE_DIR}/fail-streak"
echo 0 > "${STATE_DIR}/no-driver-alerted"
export NOW_EPOCH_CMD="echo 101000"; "$WATCHDOG"
export NOW_EPOCH_CMD="echo 101100"; "$WATCHDOG"
# BOOT_NO_IFACE + BOOT_RECOVERED, then BOOT_NO_IFACE + BOOT_FAILED
export BOOT_WAIT_SEC=1
export POST_RESET_SETTLE_SEC=2
export DEV_BOOTR="${TMPDIR}/b8a/bootrec/2-3"; mkdir -p "$DEV_BOOTR"
export USB_SYSFS_DIR_CMD="echo '${DEV_BOOTR}'"
export LEVEL1_CMD="mkdir -p '${DEV_BOOTR}/2-3:1.0/net/enxfake'"
export DRIVER_NAME_CMD="echo cdc_ncm"
run_watchdog --boot
export DEV_BOOTF="${TMPDIR}/b8a/bootfail/2-3"; mkdir -p "$DEV_BOOTF"
export USB_SYSFS_DIR_CMD="echo '${DEV_BOOTF}'"
export LEVEL1_CMD="true"
export POST_RESET_SETTLE_SEC=0
run_watchdog --boot
assert_eq "alert: ESCALATE_L1 once"   "$(count_in "$ALERT_FILE" 'ESCALATE_L1:')" "1"
assert_eq "alert: ESCALATE_L2 once"   "$(count_in "$ALERT_FILE" 'ESCALATE_L2:')" "1"
assert_eq "alert: ESCALATE_L3 once"   "$(count_in "$ALERT_FILE" 'ESCALATE_L3_REBOOT:')" "1"
assert_eq "alert: RECOVERED once"     "$(count_in "$ALERT_FILE" 'RECOVERED: LAN probe')" "1"
assert_eq "alert: skipped once in streak" "$(count_in "$ALERT_FILE" 'LEVEL3_SKIPPED_NO_DRIVER:')" "1"
assert_eq "alert: BOOT_NO_IFACE fired" "$(count_in "$ALERT_FILE" 'BOOT_NO_IFACE:')" "2"
assert_eq "alert: BOOT_RECOVERED once" "$(count_in "$ALERT_FILE" 'BOOT_RECOVERED:')" "1"
assert_eq "alert: BOOT_FAILED once"    "$(count_in "$ALERT_FILE" 'BOOT_FAILED:')" "1"
assert_eq "alert: PROBE_FAIL never"    "$(count_in "$ALERT_FILE" 'PROBE_FAIL')" "0"

echo "=== Test B8b: a failing ALERT_CMD is transparent apart from ALERT_FAILED ==="
# Reference run (no ALERT_CMD) vs identical run with a failing ALERT_CMD.
make_env b8ref
export IFACE=""; export PROBE_CMD="$FAILPROBE"; export UPTIME_SEC_CMD="echo 3600"
export USB_SYSFS_DIR_CMD="false"
echo 2 > "${STATE_DIR}/fail-streak"   # next miss hits FAIL_THRESHOLD -> ESCALATE_L1 (one alert)
export NOW_EPOCH_CMD="echo 400000"
"$WATCHDOG"
REFLOG="$LOG_FILE"
make_env b8b
ALERT_BAD="${TMPDIR}/b8b/bad"; printf '#!/usr/bin/env bash\nexit 1\n' > "$ALERT_BAD"; chmod +x "$ALERT_BAD"
export IFACE=""; export PROBE_CMD="$FAILPROBE"; export UPTIME_SEC_CMD="echo 3600"
export USB_SYSFS_DIR_CMD="false"
export ALERT_CMD="$ALERT_BAD"
echo 2 > "${STATE_DIR}/fail-streak"
export NOW_EPOCH_CMD="echo 400000"
run_watchdog
assert_eq "exit status unchanged" "$RC" "0"
assert_eq "ALERT_FAILED logged once" "$(count_in "$LOG_FILE" 'ALERT_FAILED')" "1"
assert_eq "log body unchanged apart from ALERT_FAILED" \
  "$(grep -v 'ALERT_FAILED' "$LOG_FILE" | sed -E 's/^\[[^]]*\] //')" \
  "$(sed -E 's/^\[[^]]*\] //' "$REFLOG")"

echo
echo "Summary: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
