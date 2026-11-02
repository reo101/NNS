# Android filesystem access from NixOS

## Status

The Pixel 7 Pro (cheetah) runs Android 16 on slot A. Android userdata is
metadata-encrypted with `dm-default-key` and file-based encrypted with
fscrypt. A mainline kernel cannot mount it without Android's KeyMint and
`vold` stack, or without extracted keys.

Two paths exist:

- The AVF guest `nns-guest` boots NixOS aarch64 from image files in
  `/data/nix/var/avf/payload`. The Android host serves
  `/storage/emulated`, `/data/nix/var/avf/app-data/files`, and `/data/nix`
  to the guest over virtiofs. This path works today.
- A mainline slot B boot can run NixOS, but it cannot read stock Android
  userdata. That needs a crypto-stack port or key extraction. It is a
  separate project from the slot B image work.

This document records checked facts, the experiments that support them, and
the remaining work.

## Phone facts

Read-only probe over `ssh cheetah`, which is Android, not the Omarchy kernel.

| Item | Value |
| --- | --- |
| Build | Android 16, `BP4A.251205.006`, `cheetah`, user build |
| Slot | `ro.boot.slot_suffix=_a` |
| Root | `uid=0`, SELinux `Enforcing`, `ro.debuggable=0`, `ro.secure=1` |
| `/data` | `/dev/block/dm-53`, f2fs, 110G total, 95G used, 15G free |
| `userdata` | `/dev/block/sda31`, 115251284 KiB, about 110 GiB |
| `/metadata` | `/dev/block/sda8`, f2fs, 62M total, 44M used |
| `super` | `/dev/block/sda30`, 8331264 KiB, about 8 GiB |
| Crypto | `ro.crypto.state=encrypted`, `ro.crypto.type=file` |
| Metadata | `ro.crypto.metadata.enabled=true` |
| Hypervisor | `ro.boot.hypervisor.version=kvm.arm-protected` |
| AVF | `/apex/com.android.virt/bin/crosvm` and `virtualizationservice` |
| KVM | `/dev/kvm` exists; `vm.supported=1`; `protected_vm.supported=1` |
| USB | role switch present; current role `device`; current power `sink` |

The stock 6.1.134 kernel has the AVF pieces and the Android crypto targets:

```text
CONFIG_DM_DEFAULT_KEY=y
CONFIG_FS_ENCRYPTION=y
CONFIG_FS_ENCRYPTION_INLINE_CRYPT=y
CONFIG_F2FS_FS=y
CONFIG_VIRTIO_FS=y
CONFIG_KVM=y
CONFIG_USB_CONFIGFS_NCM=y
CONFIG_USB_DWC3_DUAL_ROLE=y
CONFIG_TYPEC=y
CONFIG_NFS_FS is not set
```

The stock kernel is built for AVF and virtiofs, not for NFS root. The Omarchy
mainline kernel is the reverse: it can do USB networking and NFS with config
work, but it has no `dm-default-key` and no `FS_ENCRYPTION` in its fragment.

## The encryption model

Android mounts `/data` in two layers.

1. Metadata encryption. `userdata` (`sda31`) is mapped through
   `dm-default-key` to `dm-53`. The key is not on the disk in usable form.
   KeyMint unwraps it through Trusty, with key blobs in the `metadata`
   partition (`sda8`). If `metadata` is lost, the data is cryptographically
   gone.
2. File-based encryption. On `dm-53`, f2fs runs with `inlinecrypt`, and
   `vold` installs fscrypt keys. The keys live in
   `/data/misc/vold/user_keys/{ce,de}` as `keymaster_key_blob`,
   `encrypted_key`, `secdiscardable`, and `stretching`. The `de` keys are
   device-encrypted; the `ce` keys are credential-encrypted. `/data/media/0`
   is credential-encrypted, so it is not readable before the user unlocks.

A mainline kernel has no KeyMint client and no `vold`. Even with the
`dm-default-key` key, the fscrypt keys are wrapped by the TEE and unwrapped
only after the user credential is verified. This is the barrier. It is not a
driver gap.

The Omarchy kernel fragment has `CONFIG_BLK_INLINE_ENCRYPTION=y` and
`CONFIG_SCSI_UFS_CRYPTO=y`, but it does not list `CONFIG_DM_DEFAULT_KEY` or
`CONFIG_FS_ENCRYPTION`. A mainline mount needs both targets, the metadata key,
and the FBE keys.

## The AVF path

The live payload is `/data/nix/var/avf/payload`.

| File | Size | Role |
| --- | --- | --- |
| `kernel` | 62018048 B, about 59 MiB | NixOS aarch64 guest kernel |
| `initrd` | 27315227 B, about 26 MiB | NixOS initrd |
| `root_part` | 536870912 B, 512 MiB | `nixos-root` partition image |
| `build_part` | 17179869184 B, 16 GiB logical | `nix-upper` writable image |
| `efi_part` | 261095424 B, about 249 MiB | U-Boot and EFI payload |
| `vm_config.json` | 604 B | AVF configuration |

`vm_config.json` declares two partitions and the guest kernel command line:

```json
{"console_input_device":"ttyS0",
 "disks":[{"partitions":[
   {"label":"nixos-root","path":"$PAYLOAD_DIR/root_part","writable":true},
   {"label":"nix-upper","path":"$PAYLOAD_DIR/build_part","writable":true}],
  "writable":true}],
 "initrd":"$PAYLOAD_DIR/initrd",
 "kernel":"$PAYLOAD_DIR/kernel",
 "memory_mib":2048,
 "name":"nns-nixos",
 "network":true,
 "params":"init=/nix/store/npr2.../init+nns.system=/nix/store/npr2...+console=tty1+console=ttyS0",
 "protected":false,
 "sharedPath":[]}
```

The `npr2...` prefix is the full
`npr2aqxnhrg37j10x19jg33q87y3d0zp-nixos-system-nns-guest-26.11.20261020.02c087f`
store path.

`run-guest.sh` starts an external virtiofsd for `/data/nix` with tag
`nix-store`, read-only, then launches the client jar in a root launcher
session:

```text
/data/nix/bin/nix-enter -- env LD_PRELOAD= /system/bin/sh -c '
  virtiofsd --shared-dir=/data/nix --tag=nix-store --socket-path=... --readonly ...
  app_process /system/bin xyz.reo101.nns.avf.VirtualMachineClient ...'
```

The client log records the shares:

```text
share: /storage/emulated -> tag android
share: /data/nix/var/avf/app-data/files -> tag internal
share: /data/nix/store -> tag nix-store
VirtualizationService acquired
VM nns-guest created; capabilities=3; state directory=/data/nix/var/avf
VM started; relaying console output
U-Boot 2024.04
DRAM: 2 GiB
blk_partition ... virtio-blk#3:1 ... virtio-blk#3:2
```

The guest boots NixOS:

```text
<<< Welcome to NixOS 26.11pre1073009.ef34387ddd75 (aarch64) - ttyS0 >>>
nixos login:
```

The guest mounts:

```text
nix-store /nix virtiofs ro,relatime
nix-store[/store] /nix/store virtiofs ro,nosuid,nodev,relatime
/dev/vda2[/nix/store] /nix/store ext4 rw,relatime
/dev/vda2 /build ext4 rw,relatime
nix-daemon[596]: accepted connection from pid 613, user root (trusted)
```

The architecture is: the host Android keeps the Nix store on
`/data/nix/store`; the guest reads it through virtiofs; the guest writes
builds into `/dev/vda2` (`build_part`); the guest's NixOS root is
`/dev/vda1` (`root_part`). The client timed out after 600000 ms and crosvm
exited with success. The guest had reached a login prompt and was running
`nix-daemon`.

Two caveats are checked facts:

- `build_part` is 16 GiB logical and `/data` has 15G free. The file must be
  sparse. Actual allocation grows as the guest writes. Check `du` before
  relying on the full size.
- The `android` share is configured, but the guest mount table in the logs
  shows `nix-store` only. The missing step is one mount:

```sh
mkdir -p /mnt/android
mount -t virtiofs android /mnt/android
```

or a NixOS `fileSystems."/mnt/android" = { device = "android"; fsType =
"virtiofs"; };`. The files are decrypted by Android's FUSE and `vold`, so the
guest sees plaintext. This is the native Android filesystem mounted in
Linux.

## Experiments

A NixOS x86_64 VM with virtiofs, NFS, and the crypto tools isolated the
mechanisms from the phone.

### FBE with fscrypt

```text
mkfs.ext4 -O encrypt -F /tmp/fbe.img
mount -o loop /tmp/fbe.img /mnt/fbe
head -c 64 /dev/urandom > /tmp/fbe.key
id=$(fscryptctl add_key /mnt/fbe < /tmp/fbe.key)
fscryptctl set_policy "$id" /mnt/fbe/secret
echo "top secret..." > /mnt/fbe/secret/plain.txt
fscryptctl remove_key "$id" /mnt/fbe
```

The policy used AES-256-XTS for contents and AES-256-CTS for filenames. After
`remove_key`, `key_status` reported `Absent`, the directory listed the
encrypted filename, and `cat plain.txt` failed with `No such file or
directory`. Re-adding the same 64-byte key made the file readable again.

This is the behavior a raw Android `/data` image shows. Without the fscrypt
key, even the filename is unreadable.

### dm-crypt as the metadata analogue

Android's `dm-default-key` is not in mainline, but the key model is the same:
an external key, no LUKS header, AES-XTS over the block device.

```text
cryptsetup open --type plain --cipher aes-xts-plain64 --key-size 512 \
  --key-file /tmp/meta.key /tmp/meta.img meta
mkfs.ext4 -F /dev/mapper/meta
mount /dev/mapper/meta /mnt/meta
dmsetup table --showkeys meta
```

The live mapping printed the 64-byte key. A wrong key opened the mapping but
`mount` failed with `wrong fs type, bad option, bad superblock`. The right key
read the file back. This is the forensic path: a live Android kernel can
expose the metadata key, but the FBE keys are still needed.

### virtiofs, NFS, and a file-backed root

```text
TARGET    SOURCE    FSTYPE   OPTIONS
/mnt/host hostshare virtiofs rw,relatime
cat /mnt/host/host-file.txt
hello from the host filesystem

exportfs -v
/srv/nfs 127.0.0.1(sync,wdelay,hide,no_subtree_check,fsid=0,sec=sys,rw)
mount -t nfs -o vers=4.2 127.0.0.1:/ /mnt/nfs

truncate -s 512M /tmp/root.img
mkfs.ext4 -F /tmp/root.img
mount -o loop /tmp/root.img /mnt/rootimg
```

All three work. The AVF guest uses the virtiofs mechanism for its shares. The
NFS path is a mainline option, not an AVF option. The loop root is the
mechanism the AVF payload uses for `root_part` and `build_part`; the
difference is that the AVF host reads the file.

### Slot B image recipe

The header v4 and AVB recipe was validated off-device with the AOSP tools:

```text
mkbootimg.py --header_version 4 --kernel kernel.img --ramdisk ramdisk.img \
  --cmdline "" --output boot.img
mkbootimg.py --header_version 4 --ramdisk empty.cpio \
  --os_version 17.0.0 --os_patch_level 2026-07 --output init_boot.img
mkbootimg.py --header_version 4 --pagesize 2048 --vendor_cmdline "..." \
  --ramdisk_type platform --vendor_ramdisk_fragment empty.cpio \
  --vendor_boot vendor_boot.img
mkbootimg.py --header_version 4 --pagesize 2048 --dtb dtb.img \
  --ramdisk_type platform --vendor_ramdisk_fragment initramfs.cpio \
  --vendor_boot vendor_kernel_boot.img
avbtool add_hash_footer --image boot.img --partition_name boot \
  --partition_size 0x4000000 --algorithm SHA256_RSA4096 --key testkey.pem \
  --salt "$(sha256sum boot.img | cut -d' ' -f1)" \
  --rollback_index 1783209600
```

`avbtool verify_image` verified the footer and the SHA256 hash. The image was
padded to 64 MiB. `unpack_bootimg.py` parsed the v4 vendor ramdisk table, the
DTB, and the board ID vector. The recipe is reproducible. ABL slot switching
still needs the phone.

## The mainline slot B path

The image recipe is the easy part. The native Android filesystem is the hard
part.

Kernel configuration. The Omarchy kernel needs:

```text
CONFIG_DM_DEFAULT_KEY=y
CONFIG_FS_ENCRYPTION=y
CONFIG_FS_ENCRYPTION_INLINE_CRYPT=y
CONFIG_F2FS_FS=y
```

`dm-default-key` must be ported from the Android common kernel or replaced by
a `dm-crypt` mapping with the same key and cipher. The on-disk format is XTS.
The key and IV derivation must match. This is a patch, not a config toggle.

The metadata key. On a live Android the key is in the `dm-default-key` table.
`dmsetup table --showkeys` is the classic dump. On this phone `dmsetup` is
absent, and `dmctl table dm-53` failed with `No such device or address` from
the root shell. The failure is likely SELinux context or device-mapper
namespace, not a missing device. A proper root domain, a kernel module, or a
`vold`-adjacent context would be needed. The
`/metadata/vold/metadata_encryption/key` blob is wrapped by KeyMint.

The FBE keys. `/data/misc/vold/user_keys/{ce,de}` holds the wrapped keys.
`vold` unwraps the `ce` keys with the user credential through KeyMint and
gatekeeper. `/data/media/0` is credential-encrypted, so even the metadata key
does not expose shared storage before unlock.

Credible routes:

1. Run Android's `vold` and KeyMint in a chroot on the mainline kernel.
   OrangeFox proves the stack runs on cheetah: Android 16 base, KeyMint,
   keystore, `vold`, `weaver`, source-built KeyMint HALs for gs201. A chroot
   needs binder, the vendor HALs, Trusty IPC, the vendor libraries, and a
   matching SELinux policy. Omarchy already runs Google HALs in chroots for
   fingerprint and GNSS. This is a project.
2. Extract the keys from live Android and pass them to the new kernel. The
   metadata key is dumpable in principle. The fscrypt keys are in `vold`'s
   keyring and can be recovered from a RAM dump with `aeskeyfind`-style
   tools. This is version-specific and security-sensitive. It is forensic,
   not a daily driver.
3. Disable encryption on Android. DFE-NEO or a custom ROM without
   `metadata_encryption` and `fileencryption` makes `/data` a plain
   f2fs/ext4 image that mainline can mount. This is not stock Android, it
   requires a data format, and it breaks the security model.
4. Do not mount the raw filesystem. Use the AVF guest. The host Android holds
   the keys and serves the files over virtiofs. This is the only route that
   works today without weakening Android.

Dual-boot hygiene. Slot B is safe and reversible: flash only `boot_b`,
`init_boot_b`, `vendor_boot_b`, `vendor_kernel_boot_b`, and `dtbo_b`. Never
write `userdata`, `metadata`, `persist`, `modem_*`, or `efs*`. Disable Android
OTA, because an update writes to the inactive slot and overwrites slot B.
Mark slot B successful in `devinfo`, or accept ABL's retry fallback to slot A.
Skip fingerprint and modem provisioning during the experiment. Keep the
bootloader unlocked.

Slots in the VM. The AVF guest has no A/B slots. It boots through U-Boot and
virtio-blk. A VM cannot test ABL slot selection. The slot image recipe is
tested with `mkbootimg` and `avbtool`, but the actual `--set-active=b` flow
needs the phone. Do not conflate "the VM boots NixOS" with "slot B boots the
phone's mainline kernel".

## Options

| Option | Android data | Native FS | Works today | Effort | Catch |
| --- | --- | --- | --- | --- | --- |
| AVF guest and virtiofs | kept | yes, `android` share | yes | built | virtual hardware, no phone radios or GPU |
| Slot B and NFS root | kept | no | yes, with NFS kernel | days | tethered, no persistence |
| Slot B and USB root | kept | no | no | wait for B4c | VBUS and role switch |
| Slot B and native userdata | kept | yes | no | months | `dm-default-key`, fscrypt keys, `vold` |
| Disable encryption | lost | yes | possible | data reset | not stock, security loss |
| DualBootPatcher or MultiROM | no | no | no | historical | relied on Android decryption |

## Recommendation

For NixOS with Android data and files intact, use the AVF guest. Mount the
`android` tag in the guest and test reading a file from `/storage/emulated`.
Keep `build_part` sparse, watch `du` and `df`, and raise the client timeout
for sessions longer than 10 minutes. The host Android does the decryption.
The guest sees plaintext through virtiofs.

For NixOS on the phone's mainline kernel, separate the two tracks. First
light is slot B with NFS or USB root, with no userdata writes. The native
filesystem is a separate crypto project. The most credible route is the
OrangeFox and `vold` chroot: run Android's `vold` and KeyMint HALs in a chroot
on the Omarchy kernel, with binder and Trusty, read-only first. The kernel
needs `DM_DEFAULT_KEY` and `FS_ENCRYPTION`. Do not start by dumping keys from
a live phone. Start by proving `vold` can mount `/data` read-only in a chroot.

Do not flash `userdata` if Android's data must survive. Do not expect the AVF
guest to test the gs201 drivers. Do not treat the metadata key as sufficient.
Do not trust the 16 GiB `build_part` to fit in 15 GiB of free space without
checking actual allocation.

## Sources

- AOSP metadata encryption: `source.android.com/docs/security/features/encryption/metadata`
- AOSP file-based encryption: `source.android.com/docs/security/features/encryption/file-based`
- `dm-default-key` RFC: `lwn.net/Articles/994764`
- OrangeFox for cheetah: `github.com/leegarchat/twrp_device_google_pixels`
- crosvm on Android: `github.com/bvucode/crosvm-on-android`
- DualBootPatcher data slots: `github.com/chenxiaolong/DualBootPatcher`
- MultiROM Linux kexec: `github.com/Tasssadar/multirom/wiki`
- fbe-decrypt: `github.com/SlugFiller/fbe-decrypt`
- Android FBE key storage: `/data/misc/vold/user_keys/{ce,de}`
