# One root-supervised SSH agent and broadcast helper per Android consumer.
#
# Each instance owns a socket directory below its consumer home. NNS creates
# that directory as root with mode 0711 and pins it before use. The consumer
# reaches the sockets with mode 0666. Instances never share a profile or an
# account, because the profile carries one okc-gpg wrapper and one
# SSH_AUTH_SOCK value.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.okcAgents;
  accounts = config.accounts;

  canonicalPath =
    path:
    lib.hasPrefix "/" path
    && !(lib.hasInfix "\n" path)
    && !(lib.hasInfix "\r" path)
    && builtins.all (part: part != "" && part != "." && part != "..") (
      lib.drop 1 (lib.splitString "/" path)
    );

  accountFor =
    instance:
    if builtins.hasAttr instance.consumerAccount accounts then
      accounts.${instance.consumerAccount}
    else
      throw "services.okcAgents: consumerAccount '${instance.consumerAccount}' is not an NNS account";

  agentFor =
    instance:
    let
      account = accountFor instance;
      socketDirectory = builtins.dirOf instance.socketPath;
      socketName = builtins.baseNameOf instance.socketPath;
    in
    pkgs.writeShellScript "nns-okc-ssh-agent" ''
      set -eu
      fail() { printf 'nns-okc-ssh-agent: %s\n' "$*" >&2; exit 1; }
      home=${lib.escapeShellArg account.home}
      [ ! -L "$home" ] || fail 'consumer home is a symlink'
      # Android can expose /data/data through a platform-owned alias.
      home=$(${pkgs.coreutils}/bin/readlink -f -- "$home")
      directory="$home"/${lib.escapeShellArg (builtins.baseNameOf socketDirectory)}
      exec 3<"$home"
      home_fd=/proc/$$/fd/3
      [ "$(${pkgs.coreutils}/bin/readlink "$home_fd")" = "$home" ] || fail 'consumer home is not canonical'
      [ "$(${pkgs.coreutils}/bin/stat -L -c %u:%g "$home_fd")" = ${lib.escapeShellArg "${toString account.uid}:${toString account.gid}"} ] || fail 'consumer UID/GID changed'
      home_permissions=$(${pkgs.coreutils}/bin/stat -L -c %a "$home_fd")
      [ "$((8#$home_permissions & 002))" = 0 ] || fail 'consumer home must not grant write access to other identities'
      directory_name=${lib.escapeShellArg (builtins.baseNameOf socketDirectory)}
      target="$home_fd/$directory_name"
      [ ! -L "$target" ] || fail 'socket directory is a symlink'
      if [ ! -e "$target" ]; then ${pkgs.coreutils}/bin/mkdir -m 0711 -- "$target"; fi
      exec 4<"$target"
      directory_fd=/proc/$$/fd/4
      [ -d "$directory_fd" ] || fail 'socket directory is not a directory'
      [ "$(${pkgs.coreutils}/bin/readlink "$directory_fd")" = "$directory" ] || fail 'socket directory moved'
      [ "$(${pkgs.coreutils}/bin/stat -L -c %u "$directory_fd")" = 0 ] || fail 'socket directory must be root-owned'
      permissions=$(${pkgs.coreutils}/bin/stat -L -c %a "$directory_fd")
      [ "$((8#$permissions & 022))" = 0 ] || fail 'socket directory is writable by another identity'
      ${pkgs.coreutils}/bin/chmod 0711 "$directory_fd"
      # Pin the root-owned directory. A consumer can rename it through its home,
      # but cannot redirect socket cleanup or chmod to another file.
      socket="$directory_fd/${socketName}"
      [ ! -L "$socket" ] || fail 'socket path is a symlink'
      [ ! -e "$socket" ] || [ -S "$socket" ] || fail 'socket path is not a socket'
      ${pkgs.coreutils}/bin/rm -f -- "$socket"
      pid=
      cleanup() {
        if [ -n "$pid" ]; then
          ${pkgs.coreutils}/bin/kill "$pid" 2>/dev/null || true
          wait "$pid" 2>/dev/null || true
        fi
        ${pkgs.coreutils}/bin/rm -f -- "$socket"
      }
      trap cleanup EXIT
      trap 'exit 0' TERM INT
      ${cfg.package}/bin/okc-ssh-agent start --foreground --addr "$socket" &
      pid=$!
      attempts=0
      while [ ! -S "$socket" ]; do
        kill -0 "$pid" 2>/dev/null || fail 'agent exited before creating its socket'
        attempts=$((attempts + 1))
        [ "$attempts" -lt 200 ] || fail 'socket did not appear within ten seconds'
        ${pkgs.coreutils}/bin/sleep 0.05
      done
      ${pkgs.coreutils}/bin/chmod 0666 "$socket"
      result=0
      wait "$pid" || result=$?
      pid=
      exit "$result"
    '';

  broadcastHelper = pkgs.writeShellScript "nns-okc-broadcast" (builtins.readFile ./okc-broadcast.sh);

  broadcastServiceFor =
    instance:
    let
      socketDirectory = builtins.dirOf instance.socketPath;
    in
    pkgs.writeShellScript "nns-okc-broadcast-service" ''
      set -eu
      fail() { printf 'nns-okc-broadcast: %s\n' "$*" >&2; exit 1; }
      directory=${lib.escapeShellArg socketDirectory}
      socket=${lib.escapeShellArg instance.broadcastSocket}
      attempt=0
      while [ ! -e "$directory" ]; do
        [ "$attempt" -lt 100 ] || fail 'socket directory was not created'
        attempt=$((attempt + 1))
        sleep 0.1
      done
      [ ! -L "$directory" ] || fail 'socket directory is a symlink'
      [ "$(${pkgs.coreutils}/bin/stat -c %u:%g "$directory")" = 0:0 ] || fail 'socket directory is not root-owned'
      [ "$(${pkgs.coreutils}/bin/stat -c %a "$directory")" = 711 ] || fail 'socket directory must have mode 0711'
      # Keep the reply open after the client finishes sending its request.
      exec ${pkgs.socat}/bin/socat -t 10 UNIX-LISTEN:"$socket",fork,mode=0666,unlink-early EXEC:${broadcastHelper}
    '';

  amShimFor =
    instance:
    pkgs.writeShellScriptBin "okc-am" ''
      export OKC_SOCAT=${pkgs.socat}/bin/socat
      export OKC_BASE64=${pkgs.coreutils}/bin/base64
      export OKC_BROADCAST_SOCKET=${lib.escapeShellArg instance.broadcastSocket}
      exec ${pkgs.bash}/bin/bash ${./okc-am.sh} "$@"
    '';

  gpgWrapperFor =
    instance:
    pkgs.writeShellScriptBin "okc-gpg" ''
      export AM=${amShimFor instance}/bin/okc-am
      exec ${cfg.package}/bin/okc-gpg "$@"
    '';

  profilePackageFor =
    instance:
    pkgs.runCommand "okc-agents-profile-${instance.consumerAccount}" { } ''
      mkdir -p "$out/bin"
      ln -s ${cfg.package}/bin/okc-ssh-agent "$out/bin/okc-ssh-agent"
      ${lib.optionalString instance.gpg ''ln -s ${gpgWrapperFor instance}/bin/okc-gpg "$out/bin/okc-gpg"''}
    '';

  enabledInstances = lib.filterAttrs (_: instance: instance.enable) cfg.instances;
  profiles = lib.mapAttrsToList (_: instance: instance.profile) enabledInstances;
  consumers = lib.mapAttrsToList (_: instance: instance.consumerAccount) enabledInstances;

  instanceAssertions =
    name: instance:
    [
      {
        assertion = builtins.match "[A-Za-z0-9][A-Za-z0-9_-]*" name != null;
        message = "services.okcAgents: instance name '${name}' is not a valid service name";
      }
      {
        assertion = builtins.hasAttr instance.consumerAccount accounts;
        message = "services.okcAgents.instances.${name}: consumerAccount '${instance.consumerAccount}' is not an NNS account";
      }
      {
        assertion =
          canonicalPath instance.socketPath
          && builtins.dirOf (builtins.dirOf instance.socketPath) == (accountFor instance).home;
        message = "services.okcAgents.instances.${name}: socketPath must be canonical and in a dedicated directory directly below the consumer home";
      }
      {
        assertion =
          canonicalPath instance.broadcastSocket
          && builtins.dirOf instance.broadcastSocket == builtins.dirOf instance.socketPath;
        message = "services.okcAgents.instances.${name}: broadcastSocket must be canonical and in the same directory as socketPath";
      }
    ];
in
{
  # Keep this attrset static. Iterating over the option while the module
  # system composes modules forces the option value and recurses.
  config = lib.mkIf cfg.enable {
    assertions =
      [
        {
          assertion = lib.length profiles == lib.length (lib.unique profiles);
          message = "services.okcAgents: each enabled instance needs its own profile";
        }
        {
          assertion = lib.length consumers == lib.length (lib.unique consumers);
          message = "services.okcAgents: each enabled instance needs its own consumerAccount";
        }
      ]
      ++ lib.concatLists (
        lib.mapAttrsToList (
          name: instance: lib.optionals instance.enable (instanceAssertions name instance)
        ) cfg.instances
      );
    system.services =
      lib.mapAttrs' (
        name: instance:
        lib.nameValuePair "okc-ssh-agent-${name}" {
          nns = {
            type = "longrun";
            startAt = "unlock";
          };
          process.argv = [ (agentFor instance) ];
          process.environment.AM = "/system/bin/am";
        }
      ) enabledInstances
      // lib.mapAttrs' (
        name: instance:
        lib.nameValuePair "okc-broadcast-${name}" {
          nns = {
            type = "longrun";
            startAt = "unlock";
          };
          process.argv = [ (broadcastServiceFor instance) ];
        }
      ) enabledInstances;
    environment.profiles = lib.mapAttrs' (
      _: instance:
      lib.nameValuePair instance.profile {
        packages = [ (profilePackageFor instance) ];
        variables.SSH_AUTH_SOCK = instance.socketPath;
      }
    ) enabledInstances;
  };
}
