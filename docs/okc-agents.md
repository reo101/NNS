# OpenKeychain agents

NNS can supervise an SSH agent that uses OpenKeychain keys. It also exposes the explicit `okc-gpg` command. Neither component replaces OpenKeychain or implements the GnuPG agent protocol.

## Repositories

| Repository | Component |
| --- | --- |
| `reo101/OkcAgent` | Android companion app |
| `reo101/okc-agents` | Rust SSH agent and GPG client |
| `reo101/NNS` | Service module and NoD login environment |

Publish companion 0.3.0 first, then CLI 0.4.0, then update downstream input locks. Install the matched pair together. GPG uses protocol 2, which rejects older clients or companions instead of ignoring signing-key selectors. SSH retains protocol 0.

Use a GitHub flake input, not a local working-copy path:

```nix
okc-agents = {
  url = "github:reo101/okc-agents";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

After publishing the CLI revision, update the consumer's `okc-agents` input lock. Do not retain a lock to an unpublished revision or a local path.

## NNS configuration

Import the service module in the NNS configuration:

```nix
imports = [ (inputs.nns + "/nix/nns-system/okc-agents.nix") ];

services.okcAgents = {
  enable = true;
  package = inputs.okc-agents.packages.aarch64-linux.okc-agents;
  consumerAccount = "nix-on-droid";
  socketPath = "/data/data/com.termux.nix/files/home/.okc/ssh-agent.sock";
};
```

The named account must exist in `accounts`. Its UID, GID, and home must match the installed Android app. Its home must grant no group or other access, normally mode 0700. The service refuses a mismatch or a non-private home. It does not change the home's mode. A reinstall can change the UID.

Set the same path in the NoD configuration:

```nix
nns.sshAgentSocket = "/data/data/com.termux.nix/files/home/.okc/ssh-agent.sock";
```

Activate NNS before activating the NoD consumer. The NNS environment profile contains both clients and `SSH_AUTH_SOCK`. The NoD login exports the same socket path. The module does not shadow `gpg`.

## Socket ownership

The service starts after Android user 0 unlocks. Its socket directory must be directly below the consumer home. NNS creates that directory as root with mode 0711. The socket has mode 0666, so the Android consumer can connect. The consumer home must not grant write access to other identities. Group write is accepted because the service pins the home to the consumer's own UID and GID, and Android app homes are commonly 0711 or 0771.

The root-owned directory prevents the consumer from substituting a symlink during privileged socket cleanup or mode changes. The service pins directory descriptors before starting the agent. It rejects symlinks, non-socket files, writable socket directories, UID drift, and non-canonical paths. It does not recursively change the consumer home's ownership.

If an older experimental service created an app-owned `.okc` directory, this service refuses it. Stop the old agent and select a new, unused dedicated directory, or inspect and migrate the old directory as an administrator. Do not recursively change the home directory.

The wrapper stops its child on termination, startup failure, and socket timeout. It removes its socket after exit. The supervisor receives the child's exit status.

Declare one instance per Android application domain under `services.okcAgents.instances`. Each instance names its own account, socket directory, and profile. Instances never share a profile or an account, because a profile carries one `okc-gpg` wrapper and one `SSH_AUTH_SOCK` value. A socket in one app's private storage is not a shared socket for another app.

## Broadcast transport

The GPG client starts the companion with an Android broadcast. The NNS launcher maps only the consumer UID, so `/system/bin/am` cannot reach the zygote socket from an application UID. The client wrapper therefore sets `AM` to a shim. The shim sends one request to the root broadcast helper over `broadcast.sock` in the same directory. The helper builds the intent itself. It accepts only the two OpenKeychain proxy receivers and the `--ei`, `--esa`, `--es`, and `-a` options. It forces user 0. It rejects any other receiver, flag, or positional argument.

## Key setup

1. Install OpenKeychain and the companion fork.
2. Open OkcAgent and select the GPG signing key.
3. For SSH, select a key with an authentication subkey.
4. Allow the companion's notifications on Android 13 and later.
5. If an authorization notification appears, open it and complete the OpenKeychain request.

A debug APK and an F-Droid APK use different signing certificates. OpenKeychain authorization does not transfer between them. Select the key again after changing the signing certificate.

A hardware-backed key requires its token for a signature. A successful public-key listing does not prove that signing works.

## Supported GPG subset

The companion fork supports these actions:

- Detached and cleartext signing.
- Encryption and sign-plus-encrypt.
- Decryption and signature verification.
- Public-key export by full 16-digit key ID or email address.
- SSH public-key export by authentication subkey ID.
- `--check-permission` and `--list-config`.
- `--decrypt --metadata`, with diagnostic metadata output.
- `--backup`, with optional `--backup-secret`, for OpenKeychain encrypted backups.

`--backup` is not a GnuPG secret-key export. OpenKeychain controls its authorization and recovery code.

The client and companion reject unsupported commands. These include key listing, colon listings, fingerprints, secret-key export, import, creation, deletion, editing, keyserver operations, hidden recipients, batch mode, passphrase injection, and signed-packet `--sign` without encryption. Perform key management in OpenKeychain. No listing command triggers a backup.

`--local-user` and `--default-key` select the signing key. Invalid selectors and provider failures return failure, not a fallback signature with another key. Diagnostics and broadcasts do not enter stdout. Supported status messages use stderr with `--status-fd 2`.

## Cancellation

A disconnected GPG client interrupts its pending authorization request. SSH uses a bounded input pipe to detect client disconnection while authorization waits. Authorization waits have a two-minute limit. Notification cleanup runs on completion, cancellation, and termination.

A pending UI request does not hold the provider lock. Independent requests can complete while another request waits for the user. UI requests remain serialized separately from provider calls.

## Verification

The NNS check builds a real generation with a stub agent and executes the generated wrapper:

```sh
nix build .#checks.x86_64-linux.okc-agents
```

It covers evaluation failures, profile exports, socket modes, signal cleanup, stale sockets, early child exit, startup timeout, and symlink rejection. It also checks directory replacement during cleanup. The same fixture passed with the real CLI 0.4.0 package through its `cliPackage` argument. Root and consumer IDs are mapped to the test UID for the host test. This is not an Android SELinux test.

The CLI repository contains Rust protocol tests and a fake Android broadcast test. The companion repository compiles its actual lifecycle, GPG service, parser, and streams against Android/provider stubs. It also builds the APK from checked-in API sources. Those tests do not prove OpenKeychain cryptography or token interaction.

Earlier cheetah testing returned an SSH public key and reached `Server accepts key`. The hardware-token signature and full login did not complete. GPG reached a control connection and an authorization notification. The old three-connection startup timeout was a CLI transport defect, not proof that the Android service could not start.

The corrected sources were not deployed to cheetah during this repair. A real OpenKeychain sign/verify/encrypt/decrypt round-trip remains a separate interactive device test. No screenshots or automatic approval are part of these checks.
