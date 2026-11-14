# One root-supervised SSH agent per Android consumer account.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.okcAgents;
  account = config.accounts.${cfg.consumerAccount} or config.accounts.root;
  socketDirectory = builtins.dirOf cfg.socketPath;
  socketName = builtins.baseNameOf cfg.socketPath;
  gpgWrapper = pkgs.writeShellScriptBin "okc-gpg" ''
    export AM=/system/bin/am
    exec ${cfg.package}/bin/okc-gpg "$@"
  '';
  broadcastHelper = pkgs.writeShellScript "nns-okc-broadcast" (builtins.readFile ./okc-broadcast.sh);
  broadcastService = pkgs.writeShellScript "nns-okc-broadcast-service" ''
    set -eu
    fail() { printf 'nns-okc-broadcast: %s\n' "$*" >&2; exit 1; }
    directory=${lib.escapeShellArg socketDirectory}
    socket=${lib.escapeShellArg cfg.broadcastSocket}
    attempt=0
    while [ ! -e "$directory" ]; do
      [ "$attempt" -lt 100 ] || fail 'socket directory was not created'
      attempt=$((attempt + 1))
      sleep 0.1
    done
    [ ! -L "$directory" ] || fail 'socket directory is a symlink'
    [ "$(${pkgs.coreutils}/bin/stat -c %u:%g "$directory")" = 0:0 ] || fail 'socket directory is not root-owned'
    [ "$(${pkgs.coreutils}/bin/stat -c %a "$directory")" = 711 ] || fail 'socket directory must have mode 0711'
    exec ${pkgs.socat}/bin/socat UNIX-LISTEN:"$socket",fork,mode=0666,unlink-early EXEC:${broadcastHelper}
  '';
  profilePackage = pkgs.runCommand "okc-agents-profile" { } ''
    mkdir -p "$out/bin"
    ln -s ${cfg.package}/bin/okc-ssh-agent "$out/bin/okc-ssh-agent"
    ${lib.optionalString cfg.gpg ''ln -s ${gpgWrapper}/bin/okc-gpg "$out/bin/okc-gpg"''}
  '';
  agent = pkgs.writeShellScript "nns-okc-ssh-agent" ''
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
    [ "$((8#$home_permissions & 077))" = 0 ] || fail 'consumer home must not grant group or other access'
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
in
{
  options.services.okcAgents = {
    enable = lib.mkEnableOption "OpenKeychain SSH and GPG agents";
    package = lib.mkOption {
      type = lib.types.package;
      description = "Package providing okc-ssh-agent and okc-gpg.";
    };
    socketPath = lib.mkOption {
      type = lib.types.str;
      default = "/data/data/com.termux.nix/files/home/.okc/ssh-agent.sock";
      description = ''
        Socket inside a dedicated directory directly below the consumer home.
        NNS owns this directory as root with mode 0711. The consumer home
        restricts access. The socket has mode 0666 for the Android consumer.
      '';
    };
    consumerAccount = lib.mkOption {
      type = lib.types.str;
      default = "nix-on-droid";
      description = "Existing NNS account that consumes the SSH agent.";
    };
    profile = lib.mkOption {
      type = lib.types.str;
      default = "development";
      description = "NNS profile receiving the clients and SSH_AUTH_SOCK.";
    };
    gpg = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Add the explicit okc-gpg command, without replacing gpg.";
    };
    broadcastSocket = lib.mkOption {
      type = lib.types.str;
      default = "${builtins.dirOf config.services.okcAgents.socketPath}/broadcast.sock";
      defaultText = lib.literalExpression ''"''${dirOf config.services.okcAgents.socketPath}/broadcast.sock"'';
      description = ''
        Socket of the root broadcast helper, inside the same root-owned
        directory as the agent socket. Consumers connect with mode 0666.
      '';
    };
  };
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = builtins.hasAttr cfg.consumerAccount config.accounts;
        message = "services.okcAgents.consumerAccount must name an NNS account";
      }
      {
        assertion =
          lib.hasPrefix "/" cfg.socketPath
          && !(lib.hasInfix "\n" cfg.socketPath)
          && !(lib.hasInfix "\r" cfg.socketPath)
          && builtins.all (part: part != "" && part != "." && part != "..") (
            lib.drop 1 (lib.splitString "/" cfg.socketPath)
          )
          && builtins.dirOf socketDirectory == account.home;
        message = "services.okcAgents.socketPath must be canonical and in a dedicated directory directly below the consumer home";
      }
      {
        assertion =
          lib.hasPrefix "/" cfg.broadcastSocket
          && !(lib.hasInfix "\n" cfg.broadcastSocket)
          && !(lib.hasInfix "\r" cfg.broadcastSocket)
          && builtins.all (part: part != "" && part != "." && part != "..") (
            lib.drop 1 (lib.splitString "/" cfg.broadcastSocket)
          )
          && builtins.dirOf cfg.broadcastSocket == socketDirectory;
        message = "services.okcAgents.broadcastSocket must be canonical and in the same dedicated directory as socketPath";
      }
    ];
    system.services.okc-ssh-agent = {
      nns = {
        type = "longrun";
        startAt = "unlock";
      };
      process.argv = [ agent ];
      process.environment.AM = "/system/bin/am";
    };
    system.services.okc-broadcast = {
      nns = {
        type = "longrun";
        startAt = "unlock";
      };
      process.argv = [ broadcastService ];
    };
    environment.profiles.${cfg.profile} = {
      packages = [ profilePackage ];
      variables.SSH_AUTH_SOCK = cfg.socketPath;
    };
  };
}
