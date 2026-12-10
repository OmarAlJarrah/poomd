# poomd

poomd pauses the process that is filling your memory, then asks what to do with it.

When RAM available falls below 15% and keeps falling, poomd pauses the process that grew the most
in the last few seconds (SIGSTOP), with any that grew alike, and the next ones if memory still
falls. A paused process keeps the memory it has but takes no more. Workers with the same name
paused together appear in one notification that lists each member's growth, its command line,
working directory, application and how much RAM is left, and offers **Quit** (**Quit all**),
**Resume** (**Resume all**) or **Open System Monitor**, staying until you answer. **Quit** sends
SIGTERM then SIGCONT, gives each process 5 seconds to exit cleanly, and sends SIGKILL if it does
not quit in time or grows by 32 MiB while quitting. Once Quit or Resume takes effect, a short
notification reports what happened (or the size at which a resumed process will be asked about
again).

It is a small daemon for a Linux desktop session, written in Zig, that locks its own memory and
allocates nothing while it runs.

## Why

On a Linux desktop with systemd, memory runs out in one of two ways, and neither is kind to the
desktop:

- **The kernel's OOM killer** acts late, after minutes of swapping in which the desktop freezes,
  and then kills one process it picks by size.
- **systemd-oomd** acts earlier, but kills a whole cgroup: every process of the application's
  unit. A terminal like Alacritty runs every window, and every multiplexer server started in
  them, in one unit. One runaway test in one tab, and every terminal session goes.

macOS does something gentler: it pauses applications and asks which to quit. poomd does that for a
Linux session. It acts while RAM is still free, so the desktop never swaps, it picks one process,
not a cgroup, and the choice to kill stays yours.

## What it never touches

- The desktop itself: kwin, plasmashell and the rest of the user manager's `session.slice`. Only
  processes in `app.slice` and `background.slice` qualify.
- Terminals and multiplexers: alacritty, foot, ghostty, gnome-terminal, kitty, konsole, ptyxis,
  screen, tmux, wezterm, yakuake, zellij. Pausing one would freeze every session inside it.
- The system monitor, so that you can always open it.
- Other users' processes, and programs that run with another user's rights (set-user-ID).

poomd guards against accidents, such as a runaway test or a leak, not against a program that
wants to escape it: a process can rename itself, or leave the slices poomd watches. systemd-oomd
stays the backstop for those.

## Install

It needs Zig 0.17, libsystemd, a systemd user session and a desktop notification server. It is
built and tested on KDE Plasma 6.

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local
systemctl --user daemon-reload
systemctl --user enable --now poomd
journalctl --user --unit poomd --follow
poomd status
```

`~/.local/bin/poomd` is the daemon and `~/.local/share/systemd/user/poomd.service` its unit. It
runs in `session.slice`, beside the desktop.

## Status and terminal answers

`poomd status` prints whether poomd is running and in which mode (`act` or `watch`), how much RAM
is available, and every paused, quitting and spared process from `$XDG_RUNTIME_DIR/poomd.state`
with its current state (`stopped`, `running` or `gone`, plus the doubling mark for spared
processes). It only reads; it locks no memory, opens no bus and writes no file. Its exit code is
`0` when poomd is running, `3` when it is not, `1` when the state file cannot be read, and `2`
for a usage error.

From a terminal, you can also answer a paused process directly: `kill -CONT PID` resumes it (and
poomd spares it at its pause size at the next check), and `kill -KILL PID` ends it immediately
(and poomd notices it is gone at the next check).

## Settings

Set them in the unit with `systemctl --user edit poomd`, as `Environment=` lines.

| Variable | Default | Meaning |
|---|---|---|
| `POOMD_LOW_PERCENT` | `15` | Memory is low below this share of RAM available, 1 to 99. |
| `POOMD_INTERVAL_MS` | `500` | How often it checks, 100 to 10000 ms. |
| `POOMD_WATCH_ONLY` | `0` | Set to `1` to report what poomd would pause without pausing anything new. |

A value outside its range stops poomd from starting, with the reason in the journal.

## How it decides

Every interval, poomd reads `/proc/meminfo`, and looks one interval ahead: at the rate RAM
available fell since the last check, how much the next will find. Memory is **low** when RAM
available is below 15%, now or by the next check, so that a fast runaway is paused a check
earlier. It is **falling** when RAM available plus swap free dropped by 64 MiB or more within the
window: the last 10 seconds at most, so that a slow leak adds up as surely as a fast one. When RAM
available is within twice the threshold, now or by the next check, poomd also reads each
qualifying process's size from `/proc`, so that it has a history by the time memory is low. A
process's size is the memory the kernel cannot drop: its anonymous and shared memory, in RAM or
in swap. Its file pages are left out, since the kernel drops them when it needs RAM.

When memory is low and falling, it pauses the process that grew the most within the window, if it
grew by 32 MiB or more, and with it every other that grew at least half as much: test workers run
side by side grow alike, and are paused together. The window starts afresh after a pause, so
that what a paused process took is not blamed on another. It pauses at most five processes until
memory recovers above the threshold. A process you resume is spared until its size reaches twice
what it was at the resume (and at least 1 GiB more), while memory is low and falling; resuming it
again sets a new mark. With `POOMD_WATCH_ONLY=1`, poomd makes the same choices and sends a short
notification instead of pausing (omitting the command line since the process stays running); any
processes already paused before a restart are still adopted and asked about.

A process is identified by its PID and start time, and signalled through a pidfd, so a PID the
kernel has reused is never signalled. Paused, quitting and spared processes are recorded in
`$XDG_RUNTIME_DIR/poomd.state`, so a restart of poomd asks again about the processes it left
paused and honours pending Quit deadlines within 60 seconds. Stopping poomd leaves paused
processes paused; starting it again asks about them. A state file that poomd cannot read is
moved to `poomd.state.unreadable` beside it, rather than replaced, so that the processes it
names can still be found.

## It refuses to run when

- it cannot lock its memory: unlocked, it could be swapped out exactly when memory runs out. A
  notification tells you, and the journal says why. A user unit may lock 8 MiB; poomd needs
  about 6.0, its `VmSize` at commit a36bfe3.
- there is no session bus or notification server: it asks before it acts, so it needs one.
- a setting is invalid.

systemd does not restart it in these cases, since a restart would not help.

The unit runs poomd under the restrictions a user unit can set: a system service's system calls,
Unix sockets only, no memory both written and run. The system monitor it opens is a service of
its own, without them.

## With systemd-oomd and earlyoom

poomd does not replace them, and needs neither disabled. It acts first, while 15% of RAM is still
available, and pausing the runaway stops the growth long before systemd-oomd's swap limit (90%)
is reached. A paused process also stops adding to memory pressure, so oomd's pressure limit calms
down too. If poomd misses something, they remain the backstop; without them, the kernel's OOM
killer is the last resort.

## License

MIT, in [LICENSE](LICENSE).
