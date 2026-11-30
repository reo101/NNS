# Keep this package separate from the Python implementation for measurements.
{ pkgs }:
pkgs.stdenvNoCC.mkDerivation {
  pname = "nns-android-apply-zig";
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
  doInstallCheck = true;
  nativeInstallCheckInputs = [ pkgs.python3 ];
  installCheckPhase = ''
    runHook preInstallCheck
    python3 ${../../tests/test-android-apply.py} "$out/bin/nns-android-apply"
    mkdir -p parity-tests
    cp ${../../tests/test-android-apply.py} parity-tests/test-android-apply.py
    cp ${../../tests/test-android-apply-parity.py} parity-tests/test-android-apply-parity.py
    python3 parity-tests/test-android-apply-parity.py \
      ${./android_apply.py} "$out/bin/nns-android-apply"
    runHook postInstallCheck
  '';
  meta.description = "Zig measurement prototype of the NNS Android settings applier";
}
