{ pkgs }:
pkgs.writeShellApplication {
  name = "nns-android-apply";
  runtimeInputs = [ pkgs.python3 ];
  text = ''
    exec ${pkgs.python3}/bin/python3 ${./android_apply.py} "$@"
  '';
}
