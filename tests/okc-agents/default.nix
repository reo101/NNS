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
    accounts.second = {
      uid = 12346;
      gid = 12346;
      home = "/nns-test/second";
    };
    services.okcAgents = {
      enable = true;
      inherit package;
      instances.consumer = {
        consumerAccount = "consumer";
        socketPath = "/nns-test/home/.okc/ssh-agent.sock";
      };
    };
  };
  system = evaluate [ base ];
  dual = evaluate [
    base
    {
      services.okcAgents.instances.second = {
        consumerAccount = "second";
        socketPath = "/nns-test/second/.okc/ssh-agent.sock";
      };
    }
  ];
  generation = system.config.system.build.toplevel;
  dualGeneration = dual.config.system.build.toplevel;
  wrapper = builtins.head system.config.system.services.okc-ssh-agent-consumer.process.argv;
  rejects =
    module:
    !(builtins.tryEval
      (evaluate [
        base
        module
      ]).config.system.build.toplevel.drvPath
    ).success;
  rejectsSocket =
    path:
    rejects {
      services.okcAgents.instances.consumer.socketPath = pkgs.lib.mkForce path;
    };
in
assert system.config.system.services.okc-ssh-agent-consumer.nns.startAt == "unlock";
assert system.config.system.services.okc-broadcast-consumer.nns.startAt == "unlock";
assert system.config.services.okcAgents.instances.consumer.broadcastSocket
  == "/nns-test/home/.okc/broadcast.sock";
assert system.config.services.okcAgents.instances.consumer.profile == "okc-consumer";
assert system.config.environment.profiles.okc-consumer.variables.SSH_AUTH_SOCK
  == "/nns-test/home/.okc/ssh-agent.sock";
assert dual.config.system.services ? okc-ssh-agent-second;
assert dual.config.system.services ? okc-broadcast-second;
assert dual.config.environment.profiles ? okc-second;
assert dual.config.environment.profiles.okc-second.variables.SSH_AUTH_SOCK
  == "/nns-test/second/.okc/ssh-agent.sock";
assert builtins.all rejectsSocket [
  "/socket"
  "relative/socket"
  "/nns-test/home/.okc/../socket"
  "/nns-test/home//socket"
  "/nns-test/home/.okc/socket\n"
  "/nns-test/home/.okc/socket\r"
  "/elsewhere/.okc/socket"
];
assert rejects { services.okcAgents.instances.consumer.consumerAccount = pkgs.lib.mkForce "absent"; };
assert rejects { services.okcAgents.instances.consumer.broadcastSocket = pkgs.lib.mkForce "/elsewhere/broadcast.sock"; };
assert rejects { services.okcAgents.instances."bad name" = { consumerAccount = "second"; socketPath = "/nns-test/second/.okc/ssh-agent.sock"; }; };
assert rejects {
  services.okcAgents.instances.second = {
    consumerAccount = "consumer";
    socketPath = "/nns-test/second/.okc/ssh-agent.sock";
  };
};
assert rejects {
  services.okcAgents.instances.second = {
    consumerAccount = "second";
    socketPath = "/nns-test/second/.okc/ssh-agent.sock";
    profile = pkgs.lib.mkForce "okc-consumer";
  };
};
pkgs.runCommand "check-okc-agents" { nativeBuildInputs = [ pkgs.python3 pkgs.socat ]; } ''
  test -x ${generation}/services/okc-ssh-agent-consumer/run
  test -x ${generation}/services/okc-broadcast-consumer/run
  grep -Fq '/bin/socat -t 10 ' ${builtins.head system.config.system.services.okc-broadcast-consumer.process.argv}
  test ! -e ${generation}/services/okc-ssh-agent-consumer/oneshot
  test ! -e ${generation}/services/okc-broadcast-consumer/oneshot
  test -x ${generation}/profiles/okc-consumer/bin/okc-gpg
  grep -q 'SSH_AUTH_SOCK' ${generation}/profiles/okc-consumer/etc/nns/environment
  test -x ${dualGeneration}/services/okc-ssh-agent-second/run
  test -x ${dualGeneration}/profiles/okc-second/bin/okc-gpg
  python3 ${./test-service.py} ${wrapper} ${pkgs.lib.optionalString (cliPackage != null) "real"}
  python3 ${../test-okc-broadcast.py} ${../../nix/nns-system/okc-broadcast.sh} ${../../nix/nns-system/okc-am.sh}
  touch "$out"
''
