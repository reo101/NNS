{
  pkgs ? import <nixpkgs> { },
  cliPackage ? null,
}:
let
  evaluate =
    modules:
    import ../../nix/nns-system.nix { nixpkgs = pkgs.path; } {
      system = pkgs.stdenv.hostPlatform.system;
      inherit pkgs;
      modules = [ ../../nix/nns-system/okc-agents.nix ] ++ modules;
    };
  stub = pkgs.writeShellScriptBin "okc-ssh-agent" ''
    exec ${pkgs.python3}/bin/python3 ${./stub-agent.py} "$@"
  '';
  package =
    if cliPackage != null then
      cliPackage
    else
      pkgs.runCommand "okc-agents-stub" { } ''
        mkdir -p "$out/bin"
        ln -s ${stub}/bin/okc-ssh-agent "$out/bin/okc-ssh-agent"
        ln -s ${pkgs.coreutils}/bin/true "$out/bin/okc-gpg"
      '';
  base = {
    accounts.consumer = {
      uid = 12345;
      gid = 12345;
      home = "/nns-test/home";
    };
    services.okcAgents = {
      enable = true;
      consumerAccount = "consumer";
      inherit package;
      socketPath = "/nns-test/home/.okc/ssh-agent.sock";
    };
  };
  system = evaluate [ base ];
  generation = system.config.system.build.toplevel;
  wrapper = builtins.head system.config.system.services.okc-ssh-agent.process.argv;
  rejects =
    module:
    !(builtins.tryEval
      (evaluate [
        base
        module
      ]).config.system.build.toplevel.drvPath
    ).success;
in
assert system.config.system.services.okc-ssh-agent.nns.startAt == "unlock";
assert system.config.system.services.okc-broadcast.nns.startAt == "unlock";
assert
  system.config.services.okcAgents.broadcastSocket
  == "/nns-test/home/.okc/broadcast.sock";
assert
  system.config.environment.profiles.development.variables.SSH_AUTH_SOCK
  == "/nns-test/home/.okc/ssh-agent.sock";
assert builtins.all (path: rejects { services.okcAgents.socketPath = pkgs.lib.mkForce path; }) [
  "/socket"
  "relative/socket"
  "/nns-test/home/.okc/../socket"
  "/nns-test/home//socket"
  "/nns-test/home/.okc/socket\n"
  "/nns-test/home/.okc/socket\r"
  "/elsewhere/.okc/socket"
];
assert rejects { services.okcAgents.consumerAccount = pkgs.lib.mkForce "absent"; };
assert builtins.all (path: rejects { services.okcAgents.broadcastSocket = pkgs.lib.mkForce path; }) [
  "relative/broadcast.sock"
  "/nns-test/home/.okc/../broadcast.sock"
  "/nns-test/home/broadcast.sock"
  "/nns-test/home/.okc/broadcast.sock\n"
];
pkgs.runCommand "check-okc-agents" { nativeBuildInputs = [ pkgs.python3 ]; } ''
  test -x ${generation}/services/okc-ssh-agent/run
  test -x ${generation}/services/okc-broadcast/run
  test ! -e ${generation}/services/okc-ssh-agent/oneshot
  test ! -e ${generation}/services/okc-broadcast/oneshot
  test -x ${generation}/profiles/development/bin/okc-gpg
  grep -q 'SSH_AUTH_SOCK' ${generation}/profiles/development/etc/nns/environment
  python3 ${./test-service.py} ${wrapper} ${pkgs.lib.optionalString (cliPackage != null) "real"}
  python3 ${../test-okc-broadcast.py} ${../../nix/nns-system/okc-broadcast.sh} ${../../nix/nns-system/okc-am.sh}
  touch "$out"
''
