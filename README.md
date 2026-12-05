# agent-watchdog-kit

**Your agent is not "up". It is either working, or it is lying to you.**

~33 hours — how long our chat bot looked perfectly alive to its watchdog while answering nothing at all. The process existed. The polling never happened. `pgrep` said healthy; the users said otherwise.

This kit is the watchdog we rebuilt after that week — a small bash watchdog plus the field manual of failure patterns it encodes, distilled from running a self-hosted agent stack (chat bots, a model gateway, web services) in production:

1. **Proof of work, not process existence** — health = a heartbeat that advances only when real work completes.
2. **Probe the real path** — the smallest real request, through the exact production route, same model and all. Alert-only: a dead upstream is not fixed by restarting your side of it.
3. **Busy is not stuck** — never restart a service whose worker child is mid-task; you may delete the very answer it was writing.
4. **Escalation windows must exceed cold-boot time** — or every honest restart escalates falsely.
5. **Write the restart timestamp before the restart** — check-then-act across a process boundary is a race.
6. **Reset counters when the boot changes** — and under shared-kernel containers, `boot_id` lies; PID 1's start time doesn't.
7. **Detach restarted daemons fully** — `setsid nohup ... & disown`, or your supervisor's cleanup will SIGTERM your service ~45 seconds later, forever.
8. **Count your supervisors** — two servers sharing a port via `SO_REUSEPORT` made one URL randomly return 200 or 403 for days.

The full incident stories are in [PATTERNS.md](PATTERNS.md).

## Quickstart

```bash
git clone https://github.com/hhellll/agent-watchdog-kit.git
cd agent-watchdog-kit
cp watchdog.env.example watchdog.env   # edit: patterns, heartbeat, restart command
WATCHDOG_CONFIG=./watchdog.env ./watchdog.sh
echo $?   # 0 healthy · 1 restarted · 2 alert · 3 misconfigured
```

Then run it from cron every 1–5 minutes.

The one thing you must do yourself: **make your service touch its heartbeat
file at the end of a real work cycle** — not from a timer thread. That single
discipline is worth more than the rest of this kit combined.

## Tests

```bash
./test-watchdog.sh
```

Spins up a fake service and walks five scenarios: healthy → dead (restart) →
restart suppressed inside the cold-boot window → busy worker left alone →
silent probe escalates to an alert without restarting anything.

## Honesty box

- This is a pattern kit, not a platform. It assumes bash, coreutils and a
  service you control. It will not monitor a third-party SaaS for you.
- Every incident in PATTERNS.md happened on the maintainer's own stack in
  2026; details that could identify the setup were removed, the failure
  mechanics were not softened.
- A watchdog is a signal, not a saviour: this kit's job is to make the
  signal truthful and the automatic hands safe.

## License

MIT © hhelll
