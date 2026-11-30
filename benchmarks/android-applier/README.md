# Android applier: Python and Zig

The Zig implementation is a measurement prototype. Build either implementation
with these package outputs. The configured `android-apply` service uses Python.

```sh
nix build .#nns-android-apply-python
nix build .#nns-android-apply-zig
```

## What the applier does

The applier reconciles a JSON profile with Android user 0. It uses Android's
`settings`, `pm`, `cmd`, `appops`, `wm`, `getprop`, and `ime` commands. It does not
install packages or change Android through a direct Binder client.

1. Open a private state directory and acquire an exclusive file lock.
2. Load the profile and a journal of original values.
3. Read the current Android state. For apps, parse `dumpsys package` to find
   requested permissions and the user-specific permission state.
4. Construct a sorted plan. Skip app permissions that the package does not
   request. Report missing packages and unsupported access operations.
5. Before each change, save its original value to `journal.json`. Do not replace
   an original value already recorded by an earlier profile.
6. Run the Android command and read the value back. Report a failed write or a
   read-back mismatch.
7. Restore the original value when a setting is removed from the profile.
   Remove the journal entry only after a successful read-back.

Supported app options include permission groups, foreground/background and
precise location, battery exemption, special access operations, automatic
permission reset, enabled/suspended state, link handling, locale, and default
roles. Supported system options include display, time, language, device name,
Data Saver, location, keyboard, and raw `system`, `secure`, and `global` settings.

Use `plan` or `apply --dry-run` to read state without changing Android settings.
Use `restore` to restore all recorded originals. These commands create the
state directory and lock file, including in plan mode.

```sh
nns-android-apply plan --profile profile.json --state /private/path/android
nns-android-apply apply --profile profile.json --state /private/path/android
nns-android-apply restore --state /private/path/android
```

The state directory uses mode 0700. The journal uses mode 0600 and an atomic
rename. This is not a transaction across Android services and the filesystem.
The implementation does not add an `fsync` durability guarantee.

## Port scope and checks

The Python implementation is the behavior reference. The Zig port uses only the
Zig standard library and runs the same Android commands. The native executable
has no Python interpreter or shell-script wrapper. Android commands can still
start their own helper processes.

The Zig port loads the journal after acquiring the lock. This prevents a stale
journal read before another apply finishes. It also checks JSON container types,
journal value types and state encodings, and integer conversions before use.
Profile files, journals, and each captured command stream have a 16 MiB limit.
The Python reference has no corresponding size limit.

The tests cover:

- The original apply, plan, repeated apply, and restore-on-removal scenario.
- System settings and app settings against fake Android commands.
- Both directions of journal handoff between Python and Zig.
- Missing packages, invalid package names, unsupported schema/user values, and
  a write that succeeds but fails its read-back.
- Malformed profiles/journals, integer bounds, and a lock held by another process.
- Native Zig parser, mapping, validation, and numeric-format tests.

Host fixtures do not prove that every Android version accepts every command.
Device measurements use read-only plans, not permission or settings writes.

## Measurement method

`measure.py` alternates the order of the two executables. It reports the median
and nearest-rank p95 of wall time after warmup. It uses two plans:

- `empty-plan`: parse JSON, open state, acquire the lock, and print an empty plan.
- `raw-settings-plan-20`: add twenty `settings get` queries and plan twenty values.

On the host, the query fixture is a shell script with a `printf` builtin. On the
phone, use `--real-settings` to run actual read-only Android settings queries.
Neither scenario measures write, verification, or restoration time.

RSS measurements run separately with GNU or Toybox `time -v`. Direct `wait4`
results from a Python parent can include an inherited RSS minimum after fork.
The native timer avoids that artifact. Its result is a maximum, not the sum of
all process RSS values. Android helper processes can contribute to that maximum.

```sh
nix shell nixpkgs#python3 nixpkgs#time -c python3 \
  benchmarks/android-applier/measure.py \
  --python /path/to/python-package/bin/nns-android-apply \
  --zig /path/to/zig-package/bin/nns-android-apply \
  --rss-time /path/to/time --runs 30 --warmup 5
```

Use `--python-safe-path` for a control measurement with `PYTHONSAFEPATH=1`.
The reference Nix package invokes a Python file directly under `/nix/store`.
Python normally adds that directory to its import search path. Searching this
large directory can add startup time and memory use. The control measurement
excludes that packaging cost without changing the applier's Python source.

## Results

Measured on 2026-12-01. Each wall-time result uses 20 runs after 3 warmups.
Each RSS result is the median of 5 separate native-timer runs.

### Cheetah: real Android settings queries

Cheetah ran kernel 6.1.162 on aarch64. The reference used the installed Nix
Python 3.14.7 and the unchanged Python script in a private temporary directory.
The static Zig executable used Zig 0.17.1, `-O ReleaseSmall -fstrip`, and
`-target aarch64-linux-musl`. Both received the same profile and command PATH.

| Plan | Python median / p95 | Zig median / p95 | Python / Zig peak RSS |
|---|---:|---:|---:|
| Empty | 86.966 / 99.157 ms | 1.983 / 2.591 ms | 19644 / 3560 KiB |
| Twenty settings queries | 978.965 / 1063.975 ms | 794.943 / 881.151 ms | 19792 / 4888 KiB |

The empty plan was about 44 times faster. The twenty-query plan took about
19% less time. Android command startup and Binder calls account for much of the
query time in both versions.

Only `plan` ran on the phone. The temporary binaries, profiles, and state
directories were removed after measurement. No service generation was activated
and no Android settings or permissions were written.

Raw data: [cheetah.json](cheetah.json).

### Host: packaged executables

The host ran x86_64 Linux 6.18.64. The Nix package used Zig 0.17.0 with
`-O ReleaseSmall -fstrip -target x86_64-linux-musl`. The reference package used
Python 3.14.8. The benchmark driver used Python 3.14.10. Host I/O load varied,
so treat these results as local comparisons, not general timing guarantees.

| Plan | Python median | Python safe-path control | Zig median, control run |
|---|---:|---:|---:|
| Empty | 496.027 ms | 89.277 ms | 1.485 ms |
| Twenty fixture queries | 564.554 ms | 146.432 ms | 69.562 ms |

Empty-plan peak RSS was 82560 KiB for the reference package, 17332 KiB for the
safe-path control, and 676 KiB for Zig in the control run. Much of the original
Python package's startup cost was therefore avoidable packaging overhead.
The Zig advantage over the control is the more useful language comparison.

Raw data: [host-default.json](host-default.json) and
[host-safe-path.json](host-safe-path.json).

### Runtime size

| Artifact | Size |
|---|---:|
| Python package, full x86_64 runtime closure | 222847904 bytes (212.5 MiB) |
| Zig package, full x86_64 runtime closure | 285960 bytes (279.3 KiB) |
| Zig x86_64 executable | 285464 bytes |
| Zig aarch64 executable | 269112 bytes (262.8 KiB) |

The Zig package has no Nix store references. The compiler and Python test tools
are build dependencies, not runtime dependencies of this package. These totals
are full package closures. They are not a claim that removing the applier would
free 212.5 MiB on a phone where Python and Bash may already be shared by other
packages. Android command implementations are platform dependencies in both
versions and are outside these Nix closure totals.

Raw data: [closures.json](closures.json).

The measured Zig source SHA256 is
`050fc527f50c723d699075f9ebfe6daf87afd20a0444073ff84437a6e4d65685`.
Build the phone binary with:

```sh
nix shell nixpkgs#zig -c zig build-exe nix/nns-system/android_apply.zig \
  -O ReleaseSmall -fstrip -target aarch64-linux-musl \
  -femit-bin=zig-out/android-apply-aarch64
```

For a read-only phone comparison, copy this binary, the reference script, and
`measure.py` into a temporary directory. Create a wrapper that runs the installed
Python interpreter on the reference script. Run `measure.py` with
`--shell /system/bin/sh --real-settings --rss-time /system/bin/time` and set
`TMPDIR` to that private directory. Remove the directory after collecting the
JSON output.

### Interpretation

The main gains are removal of the interpreter dependency, lower memory use, and
lower fixed startup cost. The port does not remove Android subprocess costs.
A separate change to the Python package's import path could recover part of its
startup cost without a language change. The Zig prototype is useful for further
device apply/restore testing before selecting it as the default implementation.
