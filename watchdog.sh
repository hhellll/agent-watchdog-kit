#!/usr/bin/env bash
# agent-watchdog-kit — proof-of-work watchdog for self-hosted agent services.
#
# A process that exists is not a service that works. This watchdog checks
# EVIDENCE OF WORK (a heartbeat file that only advances when real work
# completes), optionally probes the real request path end-to-end, refuses to
# restart a service that is busy working, and escalates instead of
# restart-looping when restarts stop helping.
#
# Configuration comes from a KEY=value env file (see watchdog.env.example):
#   WATCHDOG_CONFIG=/path/to/watchdog.env ./watchdog.sh
# or from the environment directly. Exit codes:
#   0 = healthy (or busy working — left alone on purpose)
#   1 = a restart was performed
#   2 = alert raised (probe failing / restarts suppressed by the interval)
#   3 = misconfiguration
set -u

CONFIG_FILE="${WATCHDOG_CONFIG:-}"
if [ -n "$CONFIG_FILE" ] && [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
fi

SERVICE_NAME="${SERVICE_NAME:-service}"
PGREP_PATTERN="${PGREP_PATTERN:-}"          # pattern of the service's main process
HEARTBEAT_FILE="${HEARTBEAT_FILE:-}"        # file the service touches on every completed work cycle
HEARTBEAT_MAX_AGE="${HEARTBEAT_MAX_AGE:-120}"   # seconds; older = not working
BUSY_PATTERN="${BUSY_PATTERN:-}"            # pattern of a worker child: while it runs, never restart
PROBE_CMD="${PROBE_CMD:-}"                  # optional end-to-end probe; must print a non-empty result
PROBE_TIMEOUT="${PROBE_TIMEOUT:-120}"
RESTART_CMD="${RESTART_CMD:-}"              # how to (re)start the service
ALERT_CMD="${ALERT_CMD:-}"                  # optional; called with one argument: the alert text
ESCALATE_AFTER="${ESCALATE_AFTER:-2}"       # consecutive failures before alerting
MIN_RESTART_INTERVAL="${MIN_RESTART_INTERVAL:-90}"  # seconds; MUST exceed your service's cold-boot time
STATE_FILE="${STATE_FILE:-${TMPDIR:-/tmp}/${SERVICE_NAME}-watchdog.state}"
DRY_RUN="${DRY_RUN:-0}"

now_s() { date +%s; }

# Boot identity: if the machine/container restarted, counters from the old
# boot are meaningless and must not trigger instant escalation. /proc/1's
# start time is used because some container runtimes share the host kernel,
# where /proc/sys/kernel/random/boot_id never changes.
boot_identity() {
  local lt
  lt=$(ps -o lstart= -p 1 2>/dev/null | tr -d ' ')
  if [ -n "$lt" ]; then echo "$lt"; else cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown; fi
}

state_get() {
  [ -f "$STATE_FILE" ] || return 0
  awk -F= -v k="$1" '$1==k {print substr($0, length(k)+2)}' "$STATE_FILE" | tail -1
}

state_set() {
  local key="$1" val="$2" tmp
  tmp="${STATE_FILE}.tmp"
  if [ -f "$STATE_FILE" ]; then grep -v "^${key}=" "$STATE_FILE" > "$tmp" || true; else : > "$tmp"; fi
  echo "${key}=${val}" >> "$tmp"
  mv "$tmp" "$STATE_FILE"
}

alert() {
  local text="$1"
  echo "[watchdog:${SERVICE_NAME}] ALERT: $text" >&2
  if [ -n "$ALERT_CMD" ]; then
    if [ "$DRY_RUN" = "1" ]; then echo "[watchdog] DRY_RUN: would alert: $text"; else eval "$ALERT_CMD" '"$text"' || true; fi
  fi
}

do_restart() {
  local reason="$1"
  if [ -z "$RESTART_CMD" ]; then
    alert "restart needed ($reason) but RESTART_CMD is not configured"
    return 2
  fi
  local last_attempt now
  last_attempt="$(state_get last_restart_attempt)"; last_attempt="${last_attempt:-0}"
  now="$(now_s)"
  if [ $((now - last_attempt)) -lt "$MIN_RESTART_INTERVAL" ]; then
    alert "restart suppressed ($reason): last attempt $((now - last_attempt))s ago < MIN_RESTART_INTERVAL=${MIN_RESTART_INTERVAL}s (cold-boot guard)"
    return 2
  fi
  # Record the attempt BEFORE trying: two watchdog ticks must never race
  # into a double restart.
  state_set last_restart_attempt "$now"
  echo "[watchdog:${SERVICE_NAME}] restarting: $reason"
  if [ "$DRY_RUN" = "1" ]; then
    echo "[watchdog] DRY_RUN: would run: $RESTART_CMD"
  else
    eval "$RESTART_CMD" || echo "[watchdog:${SERVICE_NAME}] restart command exited non-zero" >&2
  fi
  return 1
}

main() {
  if [ -z "$PGREP_PATTERN" ] && [ -z "$HEARTBEAT_FILE" ] && [ -z "$PROBE_CMD" ]; then
    echo "[watchdog:${SERVICE_NAME}] nothing configured to check (set PGREP_PATTERN, HEARTBEAT_FILE or PROBE_CMD)" >&2
    return 3
  fi

  # Reset counters when the boot identity changes.
  local boot stored_boot
  boot="$(boot_identity)"
  stored_boot="$(state_get boot_identity)"
  if [ "$stored_boot" != "$boot" ]; then
    state_set boot_identity "$boot"
    state_set consec_fail 0
    state_set probe_fail 0
  fi

  local failures=0

  # 1) Process existence (weakest signal — never trusted alone).
  if [ -n "$PGREP_PATTERN" ]; then
    local count
    count=$(pgrep -fc "$PGREP_PATTERN" 2>/dev/null || echo 0)
    if [ "$count" -eq 0 ]; then failures=$((failures + 1)); fi
    if [ "$count" -gt 1 ]; then
      echo "[watchdog:${SERVICE_NAME}] warning: $count processes match PGREP_PATTERN (expected 1)" >&2
    fi
  fi

  # 2) Proof of work: the heartbeat must be fresh.
  local heartbeat_stale=0
  if [ -n "$HEARTBEAT_FILE" ]; then
    if [ ! -f "$HEARTBEAT_FILE" ]; then
      heartbeat_stale=1
    else
      local age=$(( $(now_s) - $(stat -c %Y "$HEARTBEAT_FILE" 2>/dev/null || stat -f %m "$HEARTBEAT_FILE") ))
      if [ "$age" -gt "$HEARTBEAT_MAX_AGE" ]; then heartbeat_stale=1; fi
    fi
    if [ "$heartbeat_stale" -eq 1 ]; then failures=$((failures + 1)); fi
  fi

  # 3) End-to-end probe of the real request path (alert-only, never restart:
  #    a dead upstream is not fixed by restarting your side of it).
  if [ -n "$PROBE_CMD" ]; then
    local out
    out=$(eval "timeout ${PROBE_TIMEOUT} ${PROBE_CMD}" 2>/dev/null || true)
    if [ -z "$out" ]; then
      local pf
      pf="$(state_get probe_fail)"; pf="${pf:-0}"; pf=$((pf + 1))
      state_set probe_fail "$pf"
      if [ "$pf" -ge "$ESCALATE_AFTER" ]; then
        alert "end-to-end probe failing ${pf}x in a row (service looks alive but does not answer)"
        return 2
      fi
      echo "[watchdog:${SERVICE_NAME}] probe failed (${pf}/${ESCALATE_AFTER})"
      return 0
    fi
    state_set probe_fail 0
  fi

  if [ "$failures" -eq 0 ]; then
    state_set consec_fail 0
    echo "[watchdog:${SERVICE_NAME}] healthy"
    return 0
  fi

  # Something is wrong. Busy is not stuck: if a worker child is mid-task,
  # a stale heartbeat is expected — restarting now would kill the work
  # (and, in pollers that commit offsets early, lose the answer entirely).
  if [ -n "$BUSY_PATTERN" ] && pgrep -f "$BUSY_PATTERN" >/dev/null 2>&1; then
    echo "[watchdog:${SERVICE_NAME}] unhealthy signals present but a worker is busy — leaving it alone"
    return 0
  fi

  local cf
  cf="$(state_get consec_fail)"; cf="${cf:-0}"; cf=$((cf + 1))
  state_set consec_fail "$cf"
  do_restart "failures=${failures} consec=${cf}"
  return $?
}

main "$@"
