# The patterns

Every pattern in this kit was paid for with a real outage on a self-hosted
agent setup (a chat bot, its model gateway, and the web services around it).
Names and addresses are removed; the failure shapes are verbatim.

## 1. Check proof of work, not process existence

**Incident.** A bot's polling loop showed up in `pgrep` for ~33 hours while
doing no polling at all: a locking regression made every iteration fail
silently before the work started. The watchdog of the day only checked that
the process existed, so it reported health for a day and a half.

**Pattern.** The service must advance a heartbeat *only when a real work
cycle completes* (a poll finishes, a job runs, a request is served). The
watchdog compares the heartbeat's mtime against a budget. Process existence
is kept as a secondary signal — it is never trusted alone.

**Corollary.** If your heartbeat is written by a timer thread that ticks
regardless of whether work succeeded, you have built a liar. Write the
heartbeat at the end of the work cycle, in the work path.

## 2. Probe the real path, end to end

**Incident.** Poller alive, heartbeat fresh — and every user message answered
with a failure notice, because the model path behind the bot was dead. All
process-level checks were green.

**Pattern.** Periodically issue the smallest real request through the exact
production path: same entry point, same wrapper, same model, same toolset.
Treat empty/timeout output as failure. Probe failures **alert a human; they
do not restart anything** — a dead upstream is not fixed by restarting your
side of it.

**Corollary (learned the hard way, twice).** The probe must use the *same*
configuration as production. A probe pinned to a different model produced
false "path is dead" alarms every 15 minutes while the bot was perfectly
healthy — and later, real model swaps had to be mirrored into the probe
definition the same hour, or the watchdog cried wolf again. When you change
the production route, change the probe in the same commit.

## 3. Busy is not stuck

**Incident pattern.** A worker answering a long request legitimately stops
advancing its heartbeat (the answer can take many minutes). A naive watchdog
restarts the loop mid-answer. Because the poller had already committed its
offset before processing, the restart didn't just delay the answer — it
deleted it.

**Pattern.** Before restarting on a stale heartbeat, check for a live worker
child. If one exists, the verdict is "busy", and the watchdog keeps its
hands off.

## 4. The escalation window must exceed cold-boot time

**Incident.** Escalation was set to 6 polls × 5 s = 30 s, but the service's
cold boot took ~40 s. Every genuine restart looked like a failure to recover
and escalated falsely.

**Pattern.** `MIN_RESTART_INTERVAL` (and any escalation budget) must be
longer than the slowest legitimate cold boot, with margin. Measure the boot;
don't guess it.

## 5. Record the restart attempt *before* attempting it

**Incident.** Restart timestamps were written after the restart attempt.
Restarts took ~5 s and the watchdog ticked every 5 s, so a second tick could
start a second restart on top of the first.

**Pattern.** Persist `last_restart_attempt` first, then act. Any
check-then-act sequence that spans a process boundary is a race until the
check writes first.

## 6. Reset counters when the boot changes

**Incident.** Watchdog state (consecutive-failure and restart counters)
survived in `$HOME` across a machine restart. The first poll after boot
inherited a dirty counter and escalated instantly.

**Pattern.** Store a boot identity next to the counters; when it changes,
reset them. Caveat: under container runtimes that share the host kernel
(e.g. systemd-nspawn), `/proc/sys/kernel/random/boot_id` does **not**
change when your container restarts. PID 1's start time does — this kit
uses that.

## 7. Detach restarted daemons fully

**Incident.** A gateway restarted with a plain `&` background job died again
~45 seconds later, in a loop: the supervisor agent's process group was
cleaned up when its run ended, SIGTERMing the child. The service flapped
every minute while every individual check "succeeded".

**Pattern.** Restart daemons with `setsid nohup ... & disown`, then verify
the daemon's session id equals its own pid — it must lead its own session,
or it belongs to yours and dies with it.

## 8. Count your supervisors

**Incident.** Two identical web-server supervisors (an original and a
duplicate started days apart) each ran a server bound to the same port with
`SO_REUSEPORT`. The kernel load-balanced connections across both; one held
a five-day-old config. Result: the same URL randomly returned 200 or 403,
with no pattern by IP, user agent, or time — diagnosed as everything except
the actual cause, for hours.

**Pattern.** A watchdog should count *supervisors and servers*, not just
check "at least one". `count > expected` is a failure mode of its own, and
the most confusing one, because every individual health check passes half
the time.

## What this kit deliberately does not do

- **It does not restart on probe failure.** Probes detect upstream death;
  restarts fix local death. Confusing the two turns an upstream outage into
  a local restart storm.
- **It does not hide its state.** One small state file you can `cat`. If you
  can't explain why the watchdog acted, the watchdog is wrong.
- **It does not replace judgment.** It buys you a truthful signal and a safe
  pair of hands. What you do with the alert is still your job.
