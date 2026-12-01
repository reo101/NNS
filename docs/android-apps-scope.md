# Android apps and settings in NNS: scope

Status: phase 1 settings-only implementation exists. Package installation, debloat, updates, and backups are not implemented.

Research target: `by-architect/Nixup` commit `eefadb9`, app version 0.1.6.
Nixup is GPL-3.0. NNS is GPL-2.0-only (see `LICENSE`). GPLv3 code cannot be copied into a GPLv2-only project. This is a hard constraint on code reuse.

## Current implementation

The Nix module is in `nix/nns-system/android.nix`. It runs the native applier
in `nix/nns-system/android_apply.zig` as the `android-apply` oneshot service
at unlock.

| Implemented | Not implemented |
| --- | --- |
| Android user 0 | Other Android users, work profiles, app clones |
| App permissions, battery, special access, enabled, paused, open links, language, default roles | Network policy, notification access, accessibility services, debloat, backups |
| System settings: dark mode, font scale, screen timeout, auto rotate, auto brightness, bold text, density, time format, time zone, automatic time, automatic time zone, language, device name, Data Saver, location, keyboard | The full Nixup system settings surface; LineageOS tables |
| Raw `system`, `secure`, and `global` settings tables | Raw LineageOS tables |
| Journal, read-back, restore on removal | App installation, updates, package signature checks |
| Dry-run `plan` mode | Update timer, status UI |

## 1. What Nixup actually is

Nixup is not a Nix-on-Droid module. It is a Magisk, KernelSU, or APatch module plus an Android app.

| Part | Role |
| --- | --- |
| Nix modules | NixOS-like options under `android.*`, plus NixOS-compatible `users`, `services`, `environment.etc`, `systemd.services`, and similar |
| Evaluation | `nixup.lib.nixupSystem` evaluates the config and writes one JSON profile (`schemaVersion = 1`) |
| Engine | Kotlin code inside the Nixup APK, started as root through `app_process`, not as the app UI |
| Module | Shell scripts under `/data/adb/modules/nixup` build, apply, start services, resume after restart, and undo |
| App | Config picker, build screen, updates, backups, services, logs, and a terminal |
| Store | A private Nix store at `/data/adb/nixup/nix`, exposed as `/nix` only inside a mount namespace |
| Root | Required. The engine runs as root through `su`; Android commands run as root |
| Platform | Android 11 or newer, arm64 |

The engine is about 12,000 lines of Kotlin. The Nix modules are about 8,700 lines of Nix. Full parity is not a small patch.

### 1.1 The profile and the engine

`nix/build.nix` turns the evaluated config into a profile. The profile contains:

- repository URLs and signing keys
- app package names, or release definitions
- per-app settings with null values removed
- system settings
- debloat entries
- services, timers, paths, `/etc` entries, users, secrets, backups
- store paths and derivations

`Apply.kt` runs the profile in this order:

1. Read the profile and check the schema.
2. Plan apps, settings, debloat, services, secrets, users, and space.
3. Stop before changing anything if a check fails.
4. Install and update apps.
5. Apply app settings.
6. Apply debloat.
7. Apply system settings.
8. Apply DAVx5 accounts, activation scripts, services.
9. Remove apps that left the config.
10. Save a generation.

`AppSettings.kt`, `SystemSettings.kt`, `Debloat.kt`, and `Installer.kt` are the parts that matter for this scope.

### 1.2 App settings semantics

Nixup has the right semantics for a declarative system:

- A setting set to `null` is not managed.
- Before the first change, the old value is written to a journal under `original/`.
- The setting is read, changed only if it differs, then read again.
- A setting the phone puts back is reported as a failure.
- When an option leaves the config, the journal value is restored.
- When Nixup is removed, every journal value is restored.
- An app that is not installed is skipped with a warning.
- An app installed by the same build is configured after installation.
- A setting the app does not ask for is skipped with a warning.
- A setting the Android version or ROM cannot support is skipped with a warning.
- A malformed option stops the build before anything changes.

The app settings cover:

- runtime permissions: camera, microphone, location, contacts, calendar, phone, call logs, SMS, nearby devices, activity, body sensors, notifications, photos, audio, files, media location
- battery optimization
- network policy: background data, unrestricted data, Wi-Fi, mobile, VPN
- special access: overlay, write settings, install unknown apps, all files, usage access, exact alarms, picture-in-picture, media management, full-screen notifications, turn screen on, Wi-Fi control, restricted settings, notification access, accessibility
- pause if unused
- enabled, paused
- debloat
- open links
- app language
- default roles: browser, dialer, SMS, home, assistant, call screening
- backup settings

### 1.3 System settings semantics

`SystemSettings.kt` uses two mechanisms:

- Android settings tables: `system`, `secure`, `global`, and LineageOS tables.
- Android commands for density, navigation mode, language, time zone, keyboard, Data Saver, and location.

The same journal and read-back rules apply. A setting that needs a feature the phone does not have is skipped with a warning. A LineageOS setting that cannot be deleted safely is not set if the phone has no value for it yet.

Nixup also maps three NixOS names:

- `networking.hostName` to `android.settings.deviceName`
- `time.timeZone` to `android.settings.time.timeZone`
- `i18n.defaultLocale` to `android.settings.language`

### 1.4 App installation

Nixup supports three sources:

| Source | How it works |
| --- | --- |
| F-Droid-style repositories | `entry.jar` is verified against a pinned SHA-256 fingerprint, `entry.json` gives `index-v2.json` and its SHA-256, and the index gives each APK's SHA-256 and signer |
| Developer releases | Obtainium-style: release URL, APK filter, optional signer pin, prerelease flag |
| Google Play | Aurora-style download with a Google account or token, split APKs, libraries |

`Installer.kt` does:

- space check before download
- one APK at a time, installed while the next downloads
- APK package name, version code, SHA-256, and signer checks
- `pm install -r --user current -S <size>` for one APK
- `pm install-create/write/commit` for split APKs
- an `owned` list of apps Nixup installed
- removal with `pm uninstall -k --user current` for apps that leave the config
- no downgrade for release APKs
- updates from the last build's profile

### 1.5 Android users

Nixup manages Android user 0 only.

- `Device.kt` says app settings are for the main user.
- `dumpsys package` is parsed for `User 0:`.
- permissions and settings use `--user 0`.
- debloat uses `--user 0`.
- installation uses `--user current`, which is the current Android user.
- Nixup does not create Android users, work profiles, or app clones.
- Nixup's `users.users` is a Linux view for SSH and services. It is not Android's user list. A user can take an app's UID through `androidApp`, but that is a Linux account mapping, not Android multi-user support.

This matches the "Android users, usually 1" assumption. NNS should keep that boundary.

## 2. What fits NNS

NNS already has the pieces Nixup had to build around:

| Nixup problem | NNS equivalent |
| --- | --- |
| Root execution | NNS activation and services already run as root |
| Service supervision | NNS has runit, s6-rc, and Dinit behind one service manager interface |
| Generations | NNS publishes generations and profiles |
| Nix store | NNS uses the canonical `/nix` store and `nix-enter` |
| Build and apply | NNS has activation and deploy tooling |
| Android commands | `/system/bin` is on the service PATH |

So NNS does not need Nixup's Magisk module, private store, mount view, or app_process engine.

The parts worth taking are the option model and the apply semantics:

- `android.repos`
- `android.packages`
- `android.apps`
- `android.settings`
- `android.adb` (optional)
- `android.backup` (optional, later)
- journal, read-back, dry-run, warnings, assertions, and restore-on-removal

## 3. What does not fit

| Nixup part | Decision |
| --- | --- |
| Magisk module and `/data/adb/nixup` layout | Do not copy. NNS has its own root and state layout. |
| Kotlin engine through `app_process` | Do not copy. It needs the Nixup APK and Android Java APIs. |
| Nixup app UI and terminal | Do not copy. NNS uses the Nix-on-Droid app and `nix-enter`. |
| Private Nix store and mount view | Do not copy. NNS already has `/nix`. |
| `users.users` Linux view | Do not copy. NNS has its own `accounts`. |
| NixOS service compatibility layer | Do not copy. NNS has its own service manager. |
| Google Play/Aurora integration | Defer. It adds a Google account, token handling, split APKs, shared libraries, and legal risk. |
| App backups | Defer. It needs Android backup APIs, restic, per-app data, accounts, and restore rules. |
| Generated `pkgs.<repo>` app names | Avoid in v1. It needs an impure evaluation with a repository index at build time. NNS deploy is pure. |

The license issue is separate from the technical fit. Nixup is GPL-3.0. NNS is GPL-2.0-only. Copying Nixup's Kotlin or Nix code into NNS would combine GPLv3-only code with GPLv2-only code, which is not allowed. Reimplement the behavior from the documented model, or relicense NNS as GPL-2.0-or-later or GPL-3.0 and keep the notices. Do not copy code silently.

GPLv2-only fits the kernel and module side of NNS: the Linux kernel is GPL-2.0-only, and the KernelSU module is kernel-adjacent. GPLv2 is also compatible with the MIT, BSD, and ISC components NNS uses. It is not compatible with GPLv3-only code and it is not compatible with Apache-2.0 code inside the same work. NNS uses Dinit as an optional runtime package, not as copied source, so that is an aggregate, not a combined work. If NNS ever copies Apache-2.0 or GPLv3 code into its own source, the license choice must change.

## 4. Proposed NNS design

### 4.1 Module and options

Add `nix/nns-system/android.nix`, imported by `nix/nns-system/module.nix`.

```nix
{
  android = {
    enable = true;

    # Android user 0 only. This is not a multi-user feature.
    user = 0;

    repos.fdroid = {
      url = "https://f-droid.org/repo";
      fingerprint = "43238d512c1e5eb2d6569f4a3afbf5523418b82e0a3ed1552770abb9a9c9ccab";
    };

    packages.fdroid = [
      "com.termux"
    ];

    apps."org.thoughtcrime.securesms" = {
      permissions.camera = true;
      battery = "unrestricted";
    };

    settings.display.darkMode = true;
  };
}
```

Design rules:

- Package names are strings. Do not generate `pkgs.fdroid` attributes in v1.
- `android.user` is fixed to 0. Use a read-only option or an assertion.
- All commands use `--user 0` where Android accepts it.
- A work profile or second user is out of scope and must not be touched.
- NNS `accounts` stay Linux accounts. Do not reuse Nixup's `users.users`.
- App settings that are not set stay `null` and are not managed.
- Invalid package names, repository URLs, fingerprints, role clashes, and bad languages fail evaluation.

### 4.2 Applier

Add a package `nix/nns-system/android-applier/` with one executable, `nns-android-apply`.

Recommended first implementation: Python 3 from nixpkgs, standard library only.

Reasons:

- No Android app, no `app_process`, no APK.
- JSON, subprocess, hashing, and HTTP are in the standard library.
- Easy to test with fake `/system/bin` commands.
- NNS already runs glibc userland in its namespace.

A Go static binary is the alternative if the signature work or process size makes Python a poor fit. A shell-only applier is possible for settings, but JSON and `dumpsys` parsing become fragile.

The applier runs as a root NNS oneshot service:

```nix
system.services.android-apply = {
  nns = {
    type = "oneshot";
    startAt = "unlock";
  };
  process.argv = [
    "${androidApplier}/bin/nns-android-apply"
    "--profile" "${androidProfile}"
  ];
};
```

State goes under `/data/nix/var/nns/android`:

| Path | Content |
| --- | --- |
| `original.json` | original values by app and setting key |
| `owned` | apps NNS installed |
| `repos/<name>/` | repository indexes and per-app metadata |
| `cache/` | downloaded APKs |
| `plan.json` | last dry-run plan |
| `apps.json` | versions of managed apps |
| `build.lock` | one apply at a time |

Modes:

| Mode | Behavior |
| --- | --- |
| `plan` | Read the phone, print changes, change nothing |
| `apply` | Plan, then apply, then read back |
| `restore` | Restore every journal value and remove owned apps |
| `update` | Install updates only |
| `status` | Print managed apps and settings |

Exit codes:

- `0`: applied, or nothing to change
- `2`: refused before changing anything
- `1`: stopped partway

A partial failure should be logged and returned as a failed run. NNS oneshot retries a failed run on each activation, so the applier must be idempotent and must not repeat a destructive step.

### 4.3 App settings implementation

Use Android CLI commands, not Android Java APIs.

| Setting group | Read | Write |
| --- | --- | --- |
| runtime permissions | `dumpsys package <pkg>` | `pm grant`, `pm revoke`, `pm set-permission-flags`, `pm clear-permission-flags` |
| app ops | `appops get <pkg> <op>` | `appops set --uid <pkg> <op> <mode>`, `appops set <pkg> <op> <mode>` |
| battery | `cmd deviceidle whitelist` | `cmd deviceidle whitelist +<pkg>` / `-<pkg>` |
| network policy | `cmd netpolicy get uid-policy <uid>` or `dumpsys netpolicy` | `cmd netpolicy set uid-policy <uid> <mask>`, or a small Android API helper for individual flags |
| enabled | `dumpsys package` | `pm enable`, `pm disable-user` |
| paused | `dumpsys package` | `pm suspend`, `pm unsuspend` |
| open links | `pm get-app-links --user 0 <pkg>` | `pm set-app-links-allowed --user 0 --package <pkg> <bool>` |
| language | `cmd locale get-app-locales <pkg> --user 0` | `cmd locale set-app-locales <pkg> --user 0 --locales <tags>` |
| default roles | `cmd role` or `dumpsys role` | `cmd role add-role-holder --user 0 <role> <pkg>`, `cmd role clear-role-holders --user 0 <role>` |
| notification access | `settings get secure enabled_notification_listeners` | `cmd notification allow_listener` / `disallow_listener` |
| accessibility | `settings get secure enabled_accessibility_services` | `settings put secure enabled_accessibility_services` |
| debloat | `pm list packages -U`, `dumpsys package` | `pm uninstall -k --user 0 <pkg>`, `cmd package install-existing --user 0 <pkg>` |

`dumpsys package` parsing is the main fragility. It differs by Android version and ROM. The applier must:

- parse only the `User 0:` block for runtime permissions and enabled state
- skip an app that is not installed for user 0
- treat an unparsable section as a warning, not a wrong write
- read the setting back after every write

Protected debloat rules from Nixup are worth keeping:

- refuse System UI, Settings, the phone app, the package installer, WebView, permission controller, documents UI, network stack, and similar
- refuse the current launcher and the current keyboard
- refuse apps that run as Android system users or are persistent
- refuse Nixup/NNS's own app (`com.termux.nix` for NNS, `dev.nixup.manager` for Nixup)
- keep data with `-k`

### 4.4 System settings implementation

The mapping is mechanical and fits Python well:

| Nixup option group | Android mechanism |
| --- | --- |
| display, sound, time, lock screen, notifications, gestures, power, developer, accessibility, privacy | `settings --user 0 get/put/delete <table> <key> <value>` |
| dark mode | `cmd uimode night yes/no` |
| density | `wm density <dpi>` / `wm density reset` |
| navigation mode | `cmd overlay enable-exclusive --user 0 --category com.android.internal.systemui.navbar.<mode>` |
| language | `cmd locale set-device-locale <tag>` or the persistent configuration path |
| time zone | `cmd alarm set-timezone <zone>` |
| keyboard | `ime enable <id>`, `ime set <id>` |
| Data Saver | `cmd netpolicy set restrict-background <bool>` |
| location | `cmd location set-location-enabled <bool> --user 0` |
| LineageOS tables | `content query/call --uri content://lineagesettings` |

Support checks matter more than the writes:

- Android version
- feature flags
- framework resources such as `config_nightDisplayAvailable`
- sensors
- LineageOS provider presence
- refresh-rate count
- vibrator presence

A missing feature produces a warning and leaves the setting alone. A setting the phone accepts but immediately reverts is a failure.

### 4.5 Package installation

This is phase 2, not phase 1.

F-Droid flow:

1. Fetch `entry.jar`.
2. Verify its JAR signature against the pinned fingerprint.
3. Read `entry.json`, get `index-v2.json` name, size, SHA-256.
4. Download `index-v2.json`, verify SHA-256.
5. Stream the index into per-app JSON, or query it directly.
6. Pick the newest stable version that fits the phone's SDK and ABI.
7. Check the APK SHA-256 and signer from the signed index.
8. Download the APK.
9. Install with `pm install -r --user 0 -S <size>`.
10. Record the app in `owned`.
11. Remove apps that left the config with `pm uninstall -k --user 0`.
12. Never downgrade.

The hard part is signature verification:

- JAR signature verification: `openssl smime -verify` plus manifest digest checks, or a small Go helper.
- APK signer verification: `apksigner verify --print-certs`, a Go APK verifier, or an `app_process` helper.
- `pm install` already enforces signature consistency for updates. It does not enforce the F-Droid index signer for a first install.

Do not skip these checks. An unsigned or unverified app install path is not acceptable on a rooted phone.

Before installs, set:

```text
settings put global verifier_verify_adb_installs 0
```

Root installs count as adb installs. Google Play Protect can otherwise wait on a screen prompt for up to an hour. Journal the old value and restore it when the option leaves the config.

### 4.6 Updates

Defer the timer in v1. NNS has no systemd timers. Options:

- a longrun service with a sleep loop
- a new NNS timer abstraction
- an external `systemd.timers` compatibility layer

The update logic itself is the same as install:

- read the last applied profile
- refresh indexes
- compare version codes
- install newer versions
- never downgrade
- write a status file for the UI or logs

Auto-update policy can be per repository, as Nixup does.

### 4.7 Generations and rollback

NNS already keeps generations. The Android applier must fit them:

- The profile JSON is part of the generation.
- The journal is global, not per generation, because it records values from before NNS first changed them.
- Applying an older generation applies its Android profile again.
- App versions are not downgraded.
- Apps that left the config are removed, with data kept.
- The applier records the versions it applied, so a rollback can show what changed.

A rollback that only restores services but leaves app settings is incomplete. The applier should run during activation, not only during deploy.

### 4.8 Dry run and status

Add `nns-android-apply plan --profile <profile>`.

It must:

- read the phone
- print the planned changes
- print warnings for unsupported settings
- print problems that would stop the build
- change nothing

NNS can expose this as a host-side `nix run` tool over SSH, or as a service-control action. Do not run it from activation until the apply path is stable.

## 5. Android users

The scope is Android user 0 only.

| Question | Decision |
| --- | --- |
| Multiple Android users | Not supported in v1 |
| Work profile | Not touched |
| App clones | Not touched |
| Per-user app settings | Not supported in v1 |
| Per-user app installs | Not supported in v1 |
| NNS Linux accounts | Separate from Android users |
| App UID mapping | Optional later, not needed for app settings |

Why:

- Nixup itself hardcodes user 0 for settings and debloat.
- Android app data is per user. A real multi-user design needs per-user state, backups, and installs.
- NNS accounts are a Linux view for SSH and services. They are not Android users.
- A service that needs an Android app's UID can use an explicit UID today. Adding `androidApp` UID lookup is possible, but it changes `/etc/passwd` at runtime and is a separate problem.

If multi-user is needed later, add `android.users.<id>` with per-user profiles, app settings, and installs. Do not pretend user 0 support is multi-user support.

## 6. Phases and effort

Estimates are engineering days, not calendar days.

| Phase | Scope | Estimate |
| --- | --- | --- |
| P0 | Spike: verify commands on cheetah, signature prototype, 16 KB check, state layout | 2-3 |
| P1 | Nix options, profile schema, Python applier, app settings, system settings, journal, dry-run, tests | 6-9 |
| P2 | F-Droid repositories, index verification, APK download, install, owned list, updates | 6-10 |
| P3 | Debloat, enabled/paused, roles, language, open links, protected-app rules | 3-5 |
| P4 | Developer releases, APK filters, signer pins | 3-5 |
| P5 | Update timer or longrun loop, auto-update policy, status file | 2-4 |
| P6 | Google Play/Aurora | 10-15 |
| P7 | Backups, restic, app data, accounts | 10-15 |

v1, settings plus F-Droid install, is about 3-4 weeks of focused work.
Full Nixup parity is months.

## 7. Risks

| Risk | Impact | Mitigation |
| --- | --- | --- |
| GPL-3.0 code reuse | License violation | Reimplement; do not copy Kotlin or Nix code; keep Nixup notices if any code is reused |
| `dumpsys` format changes | Wrong reads or writes | Parse user 0 only; test on Android 16; read back after writes |
| `cmd netpolicy` differences | Network settings fail | Probe support; read the current mask and write the whole mask; warn and skip if unavailable |
| APK signer verification | Unsigned first install | Use `apksigner`, a Go verifier, or a small `app_process` helper; do not skip |
| F-Droid index size | 70 MB download and parse | Stream, cache per app, refresh at most daily |
| `pm` verifier prompt | Install hangs | Set `verifier_verify_adb_installs=0` before installs; journal the old value |
| SELinux | Root applier blocked or writes wrong labels | Run in the NNS root namespace; do not relabel Android system paths |
| 16 KB page size | Native applier or APK libs fail on Android 16 | Build the applier for 16 KB; test APKs; do not bundle 4 KB native libs |
| Nix purity | Index fetched at evaluation | Use string package names; fetch indexes at apply time |
| Store size | Python or Go runtime on the phone | Measure; Python is acceptable, Go is smaller |
| Partial failure | Oneshot retries forever | Idempotent apply; return a clear status; do not repeat destructive steps |
| Multi-user assumption | Work profile or second user is touched | Hardcode user 0; refuse other users; document |
| App data loss | Debloat or uninstall | Use `-k`; protected list; journal enabled state |
| No app backup | Data cannot be restored | Out of scope; document |

## 8. Recommendation

Yes, integrate the ideas. Do not integrate Nixup.

Recommended sequence:

1. Build the Nix option surface and a Python applier for app settings and system settings only.
2. Run it as a root NNS oneshot service at unlock.
3. Keep Android user 0 only. Keep NNS accounts separate.
4. Add dry-run and the journal in the first version.
5. Add F-Droid app installation after the settings path is stable.
6. Add debloat, roles, enabled/paused, and language.
7. Add developer releases.
8. Add updates.
9. Defer Google Play and backups.

Do not start with `pkgs.fdroid` attributes. Do not start with Google Play. Do not copy Nixup's engine or Magisk module. Do not add Android multi-user.

The first deliverable should be a settings-only spike on cheetah:

- set dark mode
- set font scale
- grant or deny one app permission
- set one app's battery mode
- read each value back
- remove the option and confirm the original value returns
- confirm a work profile is untouched

That proves the model, the commands, the journal, and the NNS service integration before package installation and signature work add risk.

## 9. Open decisions

1. Applier language: Python 3 first, Go if signature verification or process size demands it.
2. APK signer verification: `apksigner` from Nixpkgs, a Go verifier, or a small `app_process` helper.
3. F-Droid index verification: `openssl` plus manifest checks, or a Go helper.
4. Update scheduling: longrun loop first, NNS timer abstraction later.
5. Whether NNS should expose `androidApp` UID mapping for accounts. Not needed for v1.
6. Whether NNS should ship a small status command for the app or logs. Not needed for v1.
