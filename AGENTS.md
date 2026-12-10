# AGENTS.md

poomd is a memory guard for a Linux desktop session. When RAM runs low and keeps falling, it
pauses (SIGSTOP) the process that grew the most, then asks the user through a desktop
notification whether to kill it, resume it, or open the system monitor. It is written in Zig 0.17
and talks to the notification server through libsystemd's sd-bus.

## Commands

| Command | What it does |
|---|---|
| `zig build` | Builds `zig-out/bin/poomd` (Debug). |
| `zig build test` | Runs the unit tests, the style checks in `src/tidy.zig` and `zig fmt --check`. |
| `zig build -Doptimize=ReleaseSafe --prefix ~/.local` | Installs poomd and its user unit. ReleaseSafe keeps the assertions. |
| `zig build -Doptimize=ReleaseSafe -Dtest-switches=true` | A build for the integration tests, which reads `POOMD_ONLY_CGROUP` and `POOMD_TEST_ANSWER`. Never install it. |
| `zig build integration` | Builds the integration tests' grower and stand-in notification server into `zig-out/bin`. Never installed with poomd. |

`zig build test` must pass before every commit. It also compiles the executable: Zig analyzes
only the code a build reaches, and the tests do not reach `main`. CI
(`.github/workflows/test.yml`) runs it on every pull request and on `main`, in Debug and in
ReleaseSafe, and compiles the build for the integration tests. A check that `zig build test`
gains runs there with no change to the workflow.

## Layout

Small blocks, each with one job and its own tests.

| File | Its job |
|---|---|
| `src/main.zig` | Wiring only: settings, startup, the watch loop, exit codes. |
| `src/daemon.zig` | The decisions over time, generic over its effects. No I/O but its log. |
| `src/daemon_test.zig` | Scenarios of the daemon against a simulated system. |
| `src/desktop.zig` | The real system as the daemon's context: /proc, signals, the bus. |
| `src/policy.zig` | Pure decisions: `available_project`, `memory_assess`, `sizes_carry`, `growers_find`; the admitted slices and protected names. |
| `src/question.zig` | The question's text, its buttons and the answers they give. |
| `src/config.zig` | Settings, their defaults and ranges, read from the environment. |
| `src/state_file.zig` | The state file's records, line format, atomic save and load. |
| `src/status.zig` | Read-only `poomd status` output and exit codes. |
| `src/event.zig` | What the bus callbacks record for the next tick. |
| `src/log.zig` | One line on standard error, silent in tests. |
| `src/integration_grower.zig` | The integration tests' grower, which refuses to run without a cap on its memory and swap. |
| `src/integration_notifications.zig` | The integration tests' stand-in notification server, for a private bus. |
| `src/linux/` | `procfs` (reads and parsers), `process` (identity, state, pidfd signals), `process_scan` (which processes qualify, and printable text sanitizing), `process_describe` (command line, working directory, and cgroup application), `clock`. |
| `src/dbus/` | `sd_bus` (the C declarations) and `notifications` (a generic client). |
| `src/stdx/` | `bounded_array`, the one container. |
| `testdata/tidy-planted.zig` | Tidy's rules broken on purpose, for tidy's own test. Nothing compiles it. |

## Behaviour is injected as functions

The daemon acts only through `EffectsType(Context)`: a struct of functions, passed at compile
time, each taking the context it acts in. `desktop.zig` passes the real system's,
`daemon_test.zig` a simulated one's. Each is a direct call, with no vtable or global state, and a
function of the wrong type fails the build. New behaviour that touches the world is a new
function in that table, not a call from `daemon.zig` into `linux/` or `dbus/`.

## Compile time first

Prefer a failed build to a runtime check. What poomd already checks while compiling:

- The effects' types, as above.
- Every setting's default lies within its range (`config.zig`'s `settings` table, which `parse`
  walks with `inline for`).
- One button for each answer, keyed by the answer's name (`question.zig`); the answer parser is
  `std.meta.stringToEnum`.
- `poomd.service`'s `RestartPreventExitStatus` lists exactly the permanent `Exit` codes
  (`main.zig` embeds the unit).
- The target's Linux is at least 5.3, for `pidfd_open` (`linux/process.zig`).
- The system monitor that `desktop.zig` opens is the one `policy.name_monitor` protects: its
  program's name, as the kernel cuts it to 15 characters.
- The test switches, which answer without asking, exist only in a build with `-Dtest-switches`:
  `config.parse` takes the choice as a `comptime` option, so a build for users does not contain
  the code, and refuses to run when the variables are set.
- Every buffer's size is derived from the longest thing it holds: formats, widest numbers,
  longest names.

Documents are outside the build. No code reads README.md, AGENTS.md or any other document, for
any reason, so that a change to prose never fails `zig build test`. What a document says of the
code is kept true by review.

## Platform

CachyOS and Arch Linux with KDE Plasma come first; Debian and Ubuntu may follow. Keep the
assumptions about the platform where they are listed here, so that a port changes few places:

- **Plasma.** The system monitor's program (`desktop.zig`'s `monitor_program`) and its
  15-character name, `policy.name_monitor`, which the build holds to it. The notification server
  is any freedesktop one.
- **systemd.** A user manager with `app.slice`, `background.slice` and `session.slice`, under
  `/user.slice/user-UID.slice/user@UID.service/` in cgroup v2; libsystemd's sd-bus. Arch ships
  `libsystemd.so` in `systemd-libs`; Debian needs `libsystemd-dev` to link. The unit's sandboxing
  lines (`SystemCallFilter=@system-service` and the rest) need systemd's seccomp support, which
  both have.
- **Linux 5.3 or newer**, checked at compile time.
- **zram.** CachyOS swaps to zram, the size of RAM, before its disk swap, with
  `vm.swappiness=150`. Most of `SwapFree` is then compressed RAM, not headroom, which is why
  "low" looks at `MemAvailable` alone; swap counts only towards "falling".

## Design invariants

Every change keeps these; each is there for a reason in the README.

- **The desktop comes first.** Only processes in the user manager's `app.slice` and
  `background.slice` qualify, minus the terminals and multiplexers in `names_protected`. Never
  widen this to `session.slice`, or to a whole cgroup: one Alacritty unit holds every terminal.
- **Pause, then ask.** poomd never kills on its own. It sends SIGTERM/SIGKILL only on the user's
  Quit answer, including the SIGKILL after Quit's 5 s grace period or growth while quitting.
- **Act early.** It acts while RAM is still free and falling, before the desktop is swapped out.
- **Fixed memory, locked.** No allocation at all. Every buffer is static, with a size checked at
  compile time. `mlockall` failing is a refusal to run, not a warning.
- **Its own pace.** Bus callbacks record events in a bounded queue, and the tick applies them.
  A callback acts on nothing: beyond its event, it keeps only the client's books, the slot of a
  call answered and the owner of the server's name. Nothing in the loop blocks: notifications
  are sent asynchronously.
- **Identity, not PID.** A process is its PID and start time. Signals go through a pidfd, after
  the start time is checked, so a reused PID is never signalled.
- **Only the server answers.** poomd takes ActionInvoked and NotificationClosed only from the
  owner of `org.freedesktop.Notifications`, and NameOwnerChanged only from the bus itself: each
  callback checks the sender, which the bus stamps on every message. The match rules alone do
  not: the bus delivers a signal sent to poomd alone whatever they say. Without the check, any
  client of the bus, a sandboxed one included, could press a button, or name another owner and
  have every answer ignored.
- **Names are input.** A process names itself, with any bytes, and its command line, working
  directory and unit name are input too. `process_scan.text_sanitize` (and `name_sanitize`)
  makes each valid, printable UTF-8 where it is read, from /proc or from the state file, and the
  notification's body escapes it as markup.

## Style: TigerStyle

The code follows [TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/3f5893b29b53/docs/TIGER_STYLE.md),
pinned at the version this repository adopted. Read it before writing code here. Its design goals,
in order: safety, performance, developer experience.

### Enforced by `zig build test`

`src/tidy.zig` fails the build when any of these breaks. It reads `build.zig` and every `.zig`
file under `src/` (new files are picked up automatically):

- Files are UTF-8, and lines have 100 columns at most.
- Functions have 70 lines at most. A function that returns a type, named in TitleCase ending in
  `Type`, declares the type: its methods are checked one by one instead.
- Two assertions a function on average, across production code, counting functions of more than
  four lines: a shorter one forwards a call or answers a field, and its callee's assertions cover
  it. Production code is every file of `src/` up to its first test, but `tidy.zig` and
  `*_test.zig`; build.zig and the tests check with `expect`, not `assert`. Add assertions where
  there is an invariant, never to meet the count.
- `main.zig`'s test block imports every file, or Zig would compile none of its tests.
- Code names every function that has a body, outside comments and literals, or Zig would never
  compile it. `main` and `build`, which what runs them calls, are exempt, and so are exported
  functions, which Zig compiles anyway. Names are matched by their text across the tree, so a
  function passes when code says its name for anything: another function, a field, a variable.
- Function and file names are `snake_case`; a function that returns a type is TitleCase ending
  in `Type`.
- Comments have a space after the slashes, after code too. Tidy finds a comment as the compiler
  does, outside string and character literals.
- No TODO, FIXME, XXX or HACK markers: do it now, or not at all.
- No dynamic allocation outside `tidy.zig`. The integration grower maps the memory it exists to
  take with `mmap`, which no rule names.
- `zig fmt --check` passes.

When tidy is wrong, fix tidy, with a test for the case it missed; do not work around it.

A rule that recognizes nothing leaves a clean tree clean, and passes. So each rule, a value of
tidy's `Rule`, has a plant in `testdata/tidy-planted.zig`: a line that breaks it on purpose and
ends by naming the finding it must draw (`draws: line_columns`). A rule about a whole file draws
its finding at line 0, which the test names itself, and the test adds the two plants the file
does not hold: a line that is not UTF-8, and a main.zig that imports nothing. Tidy's test holds
it to exactly those findings, and fails on a rule with no plant: a new rule comes with one. No
comment in the code exempts a line from a rule; an exception is a change to tidy, with its
reason beside it.

### Enforced by review

These need a reader. Check each in your own diff before you commit.

- **Assertions.** Assert arguments, return values, preconditions, postconditions and invariants.
  Assert both what you expect and what you do not (positive and negative space). Pair them:
  check a property where it is written and again where it is read, as `state_file.zig`'s
  `line_encode` and `line_decode` do. Split compound assertions: `assert(a); assert(b);`.
  Assert relations between constants in a `comptime` block. Assertions are for programmer
  errors. What the kernel, the bus or a file says is input: handle it, never assert it.
- **Limits on everything.** Every loop and queue has a fixed bound, as a `for (0..max)` with a
  plan for running out. The watch loop alone has no end, and `main` returns `noreturn` to say so.
- **No recursion.**
- **Explicitly sized types.** `u32` and `u64` for counts and sizes; `usize` only where Zig
  requires it, as slice indexes and system call results.
- **Simple control flow.** Split compound conditions into nested `if`s. State invariants
  positively: `if (index < count)`. Keep control flow in the parent function and leaf functions
  pure (`growers_find`, `memory_assess` and `line_encode` are pure and tested on their own).
- **All errors handled.** Every system call result is checked. A failure poomd can live with is
  logged; one it cannot makes it exit with a code from `Exit`.
- **Names.** TigerStyle's `snake_case` for functions, where Zig's own guide says camelCase: a
  deliberate choice, kept everywhere. Otherwise Zig's style: types in TitleCase, functions that
  return types in TitleCase ending in `Type` (`DaemonType`), files that are namespaces in
  snake_case. No abbreviations. Units and qualifiers last, most significant word first:
  `interval_ms`, `growth_bytes_min`, `pauses_per_episode_max`. A function taking two arguments
  of the same type takes an options struct (`sizes_carry(.{ ... })`). Helpers and callbacks
  carry their caller's name (`notify_reply_callback`). Callbacks go last in parameter lists.
- **Order.** `main` first in its file. Structs: fields, then types, then methods.
- **Explicit options.** Pass every option of a library call, rather than rely on its defaults
  (`mlockall(.{ .CURRENT = true, .FUTURE = true, .ONFAULT = false })`).
- **Comments say why.** Full sentences with a capital letter and a full stop. Tests start with a
  sentence on what they check and how.
- **Back-of-the-envelope costs.** A change to what poomd reads, or how often, updates the cost
  sketch at the top of `src/main.zig`.
- **Dependencies.** Zig, libc and libsystemd, nothing else. Tools are written in Zig.
- **Documents follow the code.** A change to a default, a range, a protected name or a cost
  updates what README.md and the cost sketch at the top of `src/main.zig` say of it, in the same
  commit: nothing else checks them.
- **Consistency is the last tiebreaker.** Clarity and simplicity come first: matching the
  surrounding code is no defence of what is unclear or wrong there.

## Verify by executing

Reading the code, or its test, cannot disagree with you. Disagreement has to come from outside:
a run, a probe, a planted defect. A claim that a change works, or that a check covers something,
rests on one of those.

- **Probe, don't read.** Run the code on real input and read what it did, its log included,
  rather than conclude from the source what it does. The integration tests below are the probe
  for the daemon.
- **Check a fact where it happens, not where it is configured.** A setting, a unit line or a
  document says what should happen; `/proc`, the journal or a run says what does. The locked
  memory is read from `/proc`, and the sandbox is tried with `systemd-run`, not reasoned out from
  the unit.
- **Break what a test claims to catch.** Plant the defect in a scratch copy of the repository
  and watch the test fail: a test that passes with the defect in place checks nothing. Tidy's
  plants are the standing form of this.
- **A check that runs is not a check that reaches.** Zig analyzes only the code a build reaches,
  so a function nothing calls is not even type-checked, and a file `main.zig` does not import
  loses its tests. Tidy finds a function that no code names, but not one named only by code that
  nothing reaches. Show that a check meets the input it exists for before you claim what it
  covers.
- **Scope a result narrowly, a defect widely.** A planted defect proves something about the site
  it was planted at: name the site. A defect belongs to its mechanism: sweep every site of it. A
  name is made safe where it is read from /proc and where it is read from the state file, so a
  fix to one is a fix to both.
- **Derive counts; never maintain them.** A number or a list in prose goes stale, and no test
  notices. Give the command that derives it. A figure that must be written down names the
  revision it was measured at.

## Testing

Unit tests cover the pure functions, with invalid input and boundary values, and a randomized
comparison of `growers_find` and `sizes_carry` against brute-force searches. `daemon_test.zig`
plays the daemon's scenarios tick by tick against a simulated system;
`grep '^test ' src/daemon_test.zig` lists them. A change to the daemon's behaviour comes with a
scenario.

The integration tests run poomd against a real process that grows. They are manual, because
they need a user manager, and **they must never run a grower without a cgroup cap**: a runaway
without one fills RAM at gigabytes a second. Where systemd-oomd runs, it then kills the whole
terminal application the test runs in, every window of it; where it does not, the desktop
freezes until the kernel's OOM killer acts.

1. Build for tests, `zig build -Doptimize=ReleaseSafe -Dtest-switches=true --prefix $DIR`, and
   the tools, `zig build integration --prefix $DIR`, with `$DIR` a scratch directory. Put
   `$DIR/bin` first on `PATH`: the steps below name the programs without a directory.
2. Start a private bus, `dbus-daemon --session --address=unix:path=$DIR/bus`, and wait for its
   socket. On it, run the stand-in notification server, `integration-notifications KEY
   REPLY_DELAY_MS PRESS_AFTER_MS`: it owns `org.freedesktop.Notifications`, answers each Notify
   `REPLY_DELAY_MS` late, and presses `KEY` (`quit`, `resume`, or `none` for no press)
   `PRESS_AFTER_MS` later. It never takes the name from a server that owns it, as the desktop's
   does while it runs, but it cannot tell the desktop's bus with that server down from a private
   one. Only the name's owner can press a button: `busctl emit` from another connection is
   ignored, which is the point.
3. Run the grower in a capped scope whose name contains `probe-poomd`:
   `systemd-run --user --scope --slice=app.slice --unit=probe-poomd-1 -p MemoryMax=3G -p MemorySwapMax=0 integration-grower 100 200 2048`,
   which takes 100 MiB every 0.2 s up to 2 GiB, then holds. It refuses to run unless its cgroup
   caps both memory and swap. For a slow leak, `8 500 2048`: poomd must pause it within the
   window. For workers alike, three growers in three scopes: poomd must pause all three in one
   interval. Start it after poomd says it is watching, so that poomd sees it grow.
4. Run poomd with `POOMD_ONLY_CGROUP=probe-poomd`, so that it touches nothing else, and
   `POOMD_LOW_PERCENT=99` so that it acts at once. `POOMD_TEST_ANSWER=quit` or `resume` answers
   without a notification; poomd refuses `POOMD_TEST_ANSWER` without `POOMD_ONLY_CGROUP`.
   Point `XDG_RUNTIME_DIR` at a scratch directory, and `DBUS_SESSION_BUS_ADDRESS` at the
   private bus.
5. Check the outcome in poomd's log: paused, then quit/killed or resumed. A resumed process is
   spared until its size doubles (and rises by at least 1 GiB) while memory is low and falling,
   then is paused a second time. For Quit's 5 s grace period, start a grower under a shell that
   ignores SIGTERM (`trap '' TERM`) and verify poomd kills it after 5 s.
6. For a restart, stop a process in a probe scope with `kill -STOP`, write its line to the state
   file (`paused PID START SIZE NOTIFICATION NAME`, with START field 22 of `/proc/PID/stat`) or
   add a `quitting PID START SIZE DEADLINE_MS NAME` line (with monotonic `DEADLINE_MS` ahead or
   within 60 s past), start poomd, and check that it adopts or finishes it. Include a stopped
   process outside the probe cgroup: poomd must leave it alone.
7. For the question itself, leave `POOMD_TEST_ANSWER` unset and let the stand-in server press a
   button: `quit 0 2000`, then `resume 8000 1000`, a reply slower than the 5 s call timeout.
   Verify the server logs a follow-up Notify without actions after the press and close. With
   `none 0 0`, a client that does not own the name, `busctl --address=... emit
   /org/freedesktop/Notifications org.freedesktop.Notifications ActionInvoked us 1 quit`, must
   leave the grower paused (state `T` in `/proc/PID/stat`), broadcast and sent to poomd alone
   with `--destination=`, poomd's unique name from `busctl --address=... list --unique`. So must
   a NameOwnerChanged that names another owner, sent to poomd alone before it asks: with `quit 0
   3000`, the server's own press must still quit. For watch-only mode, run with
   `POOMD_WATCH_ONLY=1` and verify the grower is reported once and grows to its cap without ever
   entering state `T`.
8. For `poomd status`, run it during a paused-grower run (exit 0) and after stopping poomd
   (exit 3 with the `kill -CONT PID` hint), and verify read-only operation with
   `strace -f -e trace=mlockall,socket,connect,kill,pidfd_send_signal,openat,rename poomd status`.
9. For the unit's sandbox, run poomd as a transient service with the unit's lines:
   `systemd-run --user --wait --pipe -p SystemCallFilter=@system-service ...`.

Check the locked memory after a change of buffers or libraries. `mlockall` compares the whole
mapped size, `VmSize` in `/proc/$(pidof poomd)/status`, with the 8 MiB that a user unit may
lock; later mappings must fit in what is left. Read it there, on the build you changed, not from
a figure written down: the README's "about 6.0" is one such reading, and a change that moves it
updates the README.

## Zig 0.17 notes

- `**` no longer repeats arrays: use `@splat`.
- `@intFromEnum` is `@backingInt`; `zig fmt` rewrites it.
- `linkSystemLibrary("systemd", .{})` goes through pkg-config, where `systemd` is the service
  manager's package and links nothing: `build.zig` passes `.use_pkg_config = .no`.
- A test that reads files at run time needs `has_side_effects = true` on its run step, or the
  build cache replays an old pass after the files change.
- The install prefix is not known while `build.zig` configures, so it cannot be written into a
  file: the unit names `%h/.local/bin/poomd`.
- `@embedFile` reads only inside the module's directory; a file outside it, as `poomd.service`,
  is added with `addAnonymousImport` and embedded by that name.
- `@max` of comptime integers gives the smallest integer type that holds the result: give it a
  type (`const x: u32 = @max(a, b)`) before multiplying.
- `@typeInfo(E).@"enum".fields` is gone: count an enum's values with `std.enums.values(E).len`.
- `std.mem.sort` compares an element with itself from 1024 elements up: a comparator must not
  assert that its arguments differ.

## Commits, pull requests and issues

CONTRIBUTING.md holds the rules for every commit, pull request and issue. Read it before you
commit, open a pull request or file an issue.
