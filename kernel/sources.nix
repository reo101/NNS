{ fetchurl }:
let
  # Keep shell-level download clients consistent with the project policy.
  fetch = args: fetchurl (args // {
    curlOptsList = [ "-A" "OpenAI File Downloader, XaiImageApiFetch/1.0" ];
  });
in
{
  # Upstream sources and patches are fetched by content hash; only local
  # integration fixes live in kernel/patches.
  pantah = fetch {
    name = "pantah.tar.xz";
    url = "https://github.com/yapixel/gki-build-assets/releases/download/pantah-15260412/kernel-pantah-15260412.tar.xz";
    hash = "sha256-er8MbCyqFxbC0xPf602oVSPJ6DhmzJDH34fCAKrbO/8=";
  };
  clang = fetch {
    name = "clang.tar.xz";
    url = "https://github.com/llvm/llvm-project/releases/download/llvmorg-17.0.6/clang+llvm-17.0.6-x86_64-linux-gnu-ubuntu-22.04.tar.xz";
    hash = "sha256-iE7mfWR9d+WHQMHmRWSeKa6eim/ofBN2vg86MPPMmrM=";
  };
  sukisu = fetch {
    name = "nns-sukisu-nova-builtin.tar.gz";
    url = "https://github.com/SukiSU-Nova/SukiSU-Nova/archive/4bec532dd447e2852aa8932afa768255350c103a.tar.gz";
    hash = "sha256-r8TJvGIX0iQ1Uwcjp8JlDCBu2QAhv/lbDVSJznnPQ5U=";
  };
  sukisuManager = fetch {
    name = "SukiSU-Nova-v3.0.0-arm64-v8a.apk";
    url = "https://github.com/SukiSU-Nova/SukiSU-Nova/releases/download/v3.0.0/SukiSU_Nova_v3.0.0_35000-arm64-v8a-release.apk";
    hash = "sha256-EgKtuDWmTYs99wPaeISilm+HKMExz/sp+19I0x2BrIU=";
  };
  ksudX86_64 = fetch {
    name = "ksud-x86_64-linux-android";
    url = "https://github.com/SukiSU-Nova/SukiSU-Nova/releases/download/v3.0.0/ksud-x86_64-linux-android";
    hash = "sha256-HLO/oHKsmUPahpajdS4Y/jGxNQdGEAyh+2d7XzM4sIM=";
  };
  susfs = fetch {
    name = "nns-susfs.tar.gz";
    url = "https://gitlab.com/simonpunk/susfs4ksu/-/archive/a660a45bb3c41394d62a91b505e003f0ee6c59f5/susfs4ksu-a660a45bb3c41394d62a91b505e003f0ee6c59f5.tar.gz";
    hash = "sha256-Z874ys1guqZuz+tToQJuQQ5SnVCm4maMu9sdAPZwSKg=";
  };
}
