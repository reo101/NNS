{ pkgs }:
let
  lib = pkgs.lib;
  evaluate = extraModules: lib.evalModules {
    class = "nixOnDroid";
    specialArgs = { inherit pkgs; };
    modules = [
      ../nix/nix-on-droid.nix
      {
        options.build.linkProotStatic = lib.mkOption {
          type = lib.types.bool;
          default = true;
        };
        config = {
          _module.freeformType = lib.types.lazyAttrsOf lib.types.anything;
          nns.enable = true;
          nix.package = pkgs.nix;
          user.home = "/data/data/com.termux.nix/files/home";
          user.userName = "nix";
          user.uid = 10578;
          user.gid = 10578;
          user.shell = "/system/bin/sh";
          build.installationDir = "/data/data/com.termux.nix/files";
          build.sessionInit = "/nix/etc";
          build.etc = "/nix/etc";
          home-manager.config = null;
          environment.packages = [ (pkgs.writeShellScriptBin "nix-on-droid" ''
            PROFILE_DIRECTORY="/nix/var/nix/profiles/nix-on-droid"
            printf '%s\\n' "$PROFILE_DIRECTORY"
          '') ];
          environment.path = "/nix/var/nix/profiles/profile";
          environment.binSh = "/system/bin/sh";
          environment.usrBinEnv = "/system/bin/env";
          environment.etcBackupExtension = "";
          terminal.font = null;
          terminal.colors = { };
          terminal.properties.fullscreen = "false";
        };
      }
    ] ++ extraModules;
  };
  profileNix = pkgs.symlinkJoin {
    name = "nns-test-profile-nix";
    paths = map (name: pkgs.writeShellScriptBin name ''
      exec ${pkgs.python3}/bin/python3 ${./test-nod-profile-activation.py} ${name} "$@"
    '') [ "nix" "nix-env" ];
  };
  profileConsumer = evaluate [{
    nix.package = lib.mkForce profileNix;
    home-manager = lib.mkForce {
      config.home.activationPackage = "/nix/store/test-home-manager";
      useUserPackages = true;
      backupFileExtension = null;
    };
  }];
  profileStep = name: text: pkgs.writeShellScript name ''
    set -euo pipefail
    export PATH=${profileNix}/bin:$PATH
    ${text}
  '';
  profileInstallation = profileStep "nns-test-profile-install" profileConsumer.config.build.activation.installPackages;
  profilePriority = profileStep "nns-test-profile-priority" profileConsumer.config.build.activationBefore.setPriorityHomeManagerPath;
  consumer = evaluate [ ];
  consumerAgent = evaluate [{ nns.sshAgentSocket = "/socket path/ssh.sock"; }];
  consumerGpg = evaluate [{ nns.okcGpgPackage = pkgs.hello; }];
  consumerBroadcast = evaluate [{
    nns.okcGpgPackage = pkgs.hello;
    nns.okcBroadcastSocket = "/socket path/broadcast.sock";
  }];
  gpgWrapper = lib.findFirst (package: (package.pname or package.name or "") == "okc-gpg") null
    consumerGpg.config.environment.packages;
  broadcastWrapper = lib.findFirst (package: (package.pname or package.name or "") == "okc-gpg") null
    consumerBroadcast.config.environment.packages;
  agentLoginActivation = pkgs.writeText "nns-test-agent-login" consumerAgent.config.build.activation.installLoginInner;
  defaultLoginActivation = pkgs.writeText "nns-test-default-login" consumer.config.build.activation.installLoginInner;
  consumerHome = evaluate [{
    home-manager = lib.mkForce {
      config.home.activationPackage = "/nix/store/test-home-manager";
      useUserPackages = false;
      backupFileExtension = "backup";
    };
  }];
  disabled = evaluate [{ nns.enable = lib.mkForce false; }];
  changedProperties = evaluate [{ terminal.properties.fullscreen = lib.mkForce "true"; }];
  removedProperties = evaluate [{ terminal.properties = lib.mkForce { }; }];
  terminalActivation = name: script: pkgs.writeShellScript name (''
    set -eu
  '' + lib.replaceStrings [ consumer.config.user.home ] [ "$HOME" ] script);
  propertiesActivation = terminalActivation "nns-test-terminal-properties"
    consumer.config.build.activation.linkProperties;
  changedPropertiesActivation = terminalActivation "nns-test-terminal-properties-changed"
    changedProperties.config.build.activation.linkProperties;
  removedPropertiesActivation = terminalActivation "nns-test-terminal-properties-removed"
    removedProperties.config.build.activation.unlinkProperties;
  command = lib.findFirst (package: package.name == "nns-nix-on-droid") null consumer.config.environment.packages;
  rejects = definition: !(builtins.tryEval (builtins.deepSeq (lib.evalModules {
    class = "nixOnDroid";
    specialArgs = { inherit pkgs; };
    modules = [
      ../nix/nix-on-droid.nix
      {
        options.build = lib.mkOption { type = lib.types.attrs; default = { }; };
        options.environment.sessionVariables = lib.mkOption { type = lib.types.attrs; default = { }; };
        config.environment.packages = [ ];
      }
      definition
    ];
  }).config true)).success;
in
assert command.drvPath != "";
assert consumer.config.nns.sshAgentSocket == null;
assert consumerAgent.config.nns.sshAgentSocket == "/socket path/ssh.sock";
assert !(consumer.options.nns ? systemManaged);
assert lib.hasInfix "AM=/system/bin/am" gpgWrapper.text;
assert lib.hasInfix "okc-am" broadcastWrapper.text;
assert lib.hasInfix "/socket path/broadcast.sock" broadcastWrapper.text;
assert !(lib.hasInfix "AM=/system/bin/am" broadcastWrapper.text);
assert lib.hasInfix "${builtins.unsafeDiscardStringContext "${pkgs.hello}"}/bin/okc-gpg" gpgWrapper.text;
assert !(lib.any (package: (package.pname or package.name or "") == "okc-gpg") consumer.config.environment.packages);
assert !(consumer.options.nns ? services);
assert !(consumer.options.nns ? nix);
assert !(consumer.config.build.activation ? syncNixSettings);
assert !(consumer.config.build.activation ? materializeServices);
assert lib.hasInfix (builtins.unsafeDiscardStringContext "${pkgs.nix}/bin/nix") consumer.config.build.activationBefore.checkNixVersions;
assert lib.hasInfix "/nix/var/nix/profiles/per-user/nix/nix-on-droid" consumer.config.build.activationAfter.linkProfile;
assert lib.hasInfix "HOME_MANAGER_BACKUP_EXT=backup" consumerHome.config.build.activationAfter.homeManager;
assert lib.hasInfix "/nix/store/test-home-manager/activate" consumerHome.config.build.activationAfter.homeManager;
assert !consumer.config.build.linkProotStatic;
assert lib.hasInfix "nns-termux.properties" consumer.config.build.activation.linkProperties;
assert disabled.config.build.linkProotStatic;
assert !(disabled.config.build ? activationBefore);
assert !(rejects { });
assert rejects { nns.systemManaged = true; };
assert rejects { nns.services.enable = true; };
assert rejects { nns.nix.settings.max-jobs = 1; };
assert rejects { nns.sshAgentSocket = "relative/socket"; };
assert rejects { nns.sshAgentSocket = "/socket\ninvalid"; };
assert rejects { nns.okcGpgPackage = "not-a-package"; };
assert rejects { nns.okcBroadcastSocket = "relative/socket"; };
pkgs.runCommand "check-nns-nod-consumer" {
  nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.python3 ];
} ''
  export HOME="$TMPDIR/home" DRY_RUN_CMD= VERBOSE_ARG=
  mkdir -p "$HOME/.termux"
  agent_login=$(grep -o '/nix/store/[a-z0-9]*-nns-login-inner' ${agentLoginActivation} | head -n 1)
  default_login=$(grep -o '/nix/store/[a-z0-9]*-nns-login-inner' ${defaultLoginActivation} | head -n 1)
  grep -Fq "export SSH_AUTH_SOCK='/socket path/ssh.sock'" "$agent_login"
  ! grep -q 'export SSH_AUTH_SOCK=' "$default_login"
  target="$HOME/.termux/termux.properties"
  stored="$HOME/.termux/nns-termux.properties"

  # Back up an existing unmanaged file, then publish the requested layout.
  printf 'unmanaged=true\n' > "$target"
  bash ${propertiesActivation}
  test -L "$stored"
  test -f "$target" && test ! -L "$target"
  cmp "$stored" "$target"
  grep -qx 'unmanaged=true' "$target.bak"
  source=$(readlink "$stored")
  source_digest=$(sha256sum "$source")
  test "$(stat -c %a "$target")" = 444

  # Migrate the previous app-local copy and symlink, even with equal contents.
  rm "$stored"
  cp "$target" "$stored"
  rm "$target"
  ln -s "$stored" "$target"
  bash ${propertiesActivation}
  test -L "$stored"
  test -f "$target" && test ! -L "$target"
  cmp "$stored" "$target"
  test "$(sha256sum "$source")" = "$source_digest"

  # Reapplication preserves the copy; dry activation changes neither file.
  inode=$(stat -c %i "$target")
  bash ${propertiesActivation}
  test "$(stat -c %i "$target")" = "$inode"
  DRY_RUN_CMD=echo bash ${changedPropertiesActivation}
  test "$(readlink "$stored")" = "$source"
  grep -qx 'fullscreen=false' "$target"

  # Replace a stale temporary symlink without writing through to the store.
  ln -s "$source" "$target.tmp"
  bash ${changedPropertiesActivation}
  test "$(readlink "$stored")" != "$source"
  test ! -L "$target"
  grep -qx 'fullscreen=true' "$target"
  test "$(stat -c %a "$target")" = 444
  test "$(sha256sum "$source")" = "$source_digest"
  test ! -e "$target.tmp" && test ! -L "$target.tmp"

  bash ${removedPropertiesActivation}
  test ! -e "$target" && test ! -L "$target"
  test ! -e "$stored" && test ! -L "$stored"
  grep -qx 'unmanaged=true' "$target.bak"
  python3 ${./test-nod-profile-activation.py} ${profileInstallation} ${profilePriority}
  touch "$out"
''
