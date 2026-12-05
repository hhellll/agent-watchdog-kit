#!/usr/bin/env bash
# Scenario tests for watchdog.sh — fake service, real watchdog, temp dirs.
# Run: ./test-watchdog.sh   (takes ~10 seconds)
set -u
cd "$(dirname "$0")"
KIT_DIR="$(pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"; kill $(jobs -p) 2>/dev/null' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "NOT OK - $1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected [$3] got [$2])"; fi; }

# --- fake service: touches the heartbeat every second -----------------------
cat > "$TMP/fake-service.sh" <<EOF
#!/usr/bin/env bash
while true; do touch "$TMP/heartbeat"; sleep 1; done
EOF
chmod +x "$TMP/fake-service.sh"
"$TMP/fake-service.sh" &
SVC_PID=$!

# --- restart + alert markers -------------------------------------------------
cat > "$TMP/restart.sh" <<EOF
#!/usr/bin/env bash
echo restarted >> "$TMP/restarts.log"
EOF
cat > "$TMP/alert.sh" <<EOF
#!/usr/bin/env bash
echo "\$1" >> "$TMP/alerts.log"
EOF
chmod +x "$TMP/restart.sh" "$TMP/alert.sh"

write_env() {
  cat > "$TMP/watchdog.env" <<EOF
SERVICE_NAME=testsvc
PGREP_PATTERN=fake-service[.]sh
HEARTBEAT_FILE=$TMP/heartbeat
HEARTBEAT_MAX_AGE=2
RESTART_CMD=$TMP/restart.sh
ALERT_CMD=$TMP/alert.sh
ESCALATE_AFTER=1
MIN_RESTART_INTERVAL=90
STATE_FILE=$TMP/watchdog.state
$1
EOF
}

run_wd() { WATCHDOG_CONFIG="$TMP/watchdog.env" bash "$KIT_DIR/watchdog.sh" >/dev/null 2>&1; echo $?; }

# 1) Healthy: heartbeat fresh -> exit 0, no restart ---------------------------
write_env ""
sleep 1
check "healthy service exits 0" "$(run_wd)" "0"
check "healthy service is not restarted" "$(test -f "$TMP/restarts.log" && echo yes || echo no)" "no"

# 2) Stale heartbeat + process gone -> restart --------------------------------
kill "$SVC_PID" 2>/dev/null; wait "$SVC_PID" 2>/dev/null
sleep 3
check "dead service exits 1 (restarted)" "$(run_wd)" "1"
check "restart command ran" "$(test -f "$TMP/restarts.log" && echo yes || echo no)" "yes"

# 3) Immediate second tick: restart suppressed by MIN_RESTART_INTERVAL --------
check "second tick within cold-boot window alerts instead of restarting" "$(run_wd)" "2"
check "still exactly one restart" "$(wc -l < "$TMP/restarts.log" | tr -d ' ')" "1"

# 4) Busy worker: stale heartbeat but a worker child is running -> hands off --
rm -f "$TMP/watchdog.state"
( exec -a fake-worker.py sleep 20 ) &
BUSY_PID=$!
write_env "BUSY_PATTERN=fake-worker[.]py"
check "busy service is left alone (exit 0)" "$(run_wd)" "0"
check "no restart while busy" "$(wc -l < "$TMP/restarts.log" | tr -d ' ')" "1"
kill "$BUSY_PID" 2>/dev/null

# 5) Probe failure while service looks alive -> alert only, never restart -----
"$TMP/fake-service.sh" &
SVC_PID=$!
sleep 1
write_env "PROBE_CMD=true"
check "silent probe escalates to alert (exit 2)" "$(run_wd)" "2"
check "alert was delivered" "$(test -f "$TMP/alerts.log" && echo yes || echo no)" "yes"
check "probe failure never restarts" "$(wc -l < "$TMP/restarts.log" | tr -d ' ')" "1"
kill "$SVC_PID" 2>/dev/null

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
