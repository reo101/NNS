{ pkgs }:
pkgs.stdenvNoCC.mkDerivation {
  pname = "nns-android-apply";
  version = "0.1.0";
  dontUnpack = true;
  nativeBuildInputs = [ pkgs.zig ];
  buildPhase = ''
    runHook preBuild
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    zig build-exe ${./android_apply.zig} -O ReleaseSmall -fstrip \
      -target ${pkgs.stdenv.hostPlatform.parsed.cpu.name}-linux-musl \
      -femit-bin=nns-android-apply
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    install -Dm755 nns-android-apply "$out/bin/nns-android-apply"
    runHook postInstall
  '';
  allowedReferences = [ ];
  meta.description = "Native Android settings applier for NNS";
}
