# Declarative agenix secrets for NNS.
#
# Scope: the agenix option names, the agenix-rekey rekey target contract, and a
# boot-time oneshot service that decrypts every secret to its path. Secrets are
# decrypted on the device with an identity file that root can read, normally the
# NNS host SSH key. Nothing is decrypted at build time and no plaintext reaches
# the Nix store.
#
# A secret is one of:
#
# - `file`, a ciphertext already encrypted to an identity on the device;
# - `rekeyFile`, the repository ciphertext encrypted to the master identities,
#   which agenix-rekey turns into a host ciphertext (`storageMode = "local"`)
#   or a store derivation (`storageMode = "derivation"`).
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib) mkOption types;

  cfg = config.age;
  state = config.system.stateDirectory;

  # Placeholder recipient with 0x01 in every byte, so no private key exists.
  # Copied from agenix-rekey; a host must set its real key before it can
  # decrypt anything.
  dummyPubkey = "age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqs3290gq";

  age = lib.getExe' pkgs.age "age";
  tool = name: lib.getExe' pkgs.coreutils name;

  rekey = cfg.rekey;

  # agenix-rekey derives the rekeyed file name from the host key and the source
  # ciphertext. Local storage truncates the digest to 32 characters; the
  # derivation mode keeps the full digest. Both must match agenix-rekey exactly,
  # or `agenix rekey` writes a file that NNS never reads.
  secretDigest =
    secret:
    builtins.hashString "sha256" (
      builtins.hashString "sha256" rekey.hostPubkey + builtins.hashFile "sha256" secret.rekeyFile
    );

  localSecretPath =
    secret:
    rekey.localStorageDir + "/${builtins.substring 0 32 (secretDigest secret)}-${secret.name}.age";

  cacheSecretPath = secret: "${rekey.cacheDir}/secrets/${secretDigest secret}-${secret.name}.age";

  # Secrets that this host installs. Intermediary secrets stay in the repository
  # and must never be decrypted here. A secret whose source cannot be resolved
  # is left out; the assertions reject the configuration with a readable
  # message instead of failing while the script text is built.
  resolvable =
    secret:
    secret.file != null
    || (
      secret.rekeyFile != null
      && builtins.pathExists secret.rekeyFile
      && (rekey.storageMode == "derivation" || rekey.localStorageDir != null)
    );

  installed = lib.filterAttrs (_: secret: !secret.intermediary && resolvable secret) cfg.secrets;

  rekeyedSecrets = pkgs.stdenvNoCC.mkDerivation (
    {
      name = "nns-agenix-rekeyed-secrets";
      dontUnpack = true;
      dontPatch = true;
      dontConfigure = true;
      dontBuild = true;
      dontFixup = true;
      installPhase = ''
        set -euo pipefail
        mkdir -p "$out"
        ${lib.concatMapStrings (secret: ''
          src=${cacheSecretPath secret}
          if [ ! -e "$src" ]; then
            echo "age.secrets.${secret.name}: no rekeyed secret at $src" >&2
            echo "run agenix rekey for ${config.networking.hostName} first" >&2
            exit 1
          fi
          cp -v "$src" "$out/"${lib.escapeShellArg "${secret.name}.age"}
        '') (lib.attrValues installed)}
        touch $out/success
      '';
      passthru = {
        cachePathFor = cacheSecretPath;
        inherit (rekey) cacheDir;
      };
    }
    // lib.optionalAttrs (rekey.requiredSystemFeatures != [ ]) {
      inherit (rekey) requiredSystemFeatures;
    }
  );

  # Ciphertext that the device decrypts for a secret.
  sourceOf =
    secret:
    if secret.file != null then
      secret.file
    else if rekey.storageMode == "derivation" then
      "${rekeyedSecrets}/${secret.name}.age"
    else
      localSecretPath secret;

  installSecret =
    secret:
    let
      owner = config.accounts.${secret.owner};
      group = config.accounts.${secret.group};
      directory = builtins.dirOf secret.path;
    in
    ''
      ${tool "install"} -d -m 0755 ${lib.escapeShellArg directory}
      tmp=$(${tool "mktemp"} ${lib.escapeShellArg "${secret.path}.XXXXXX"})
      trap '${tool "rm"} -f "$tmp"' EXIT
      ${age} --decrypt ${
        lib.concatMapStrings (identity: " --identity ${lib.escapeShellArg identity}") cfg.identityPaths
      } --output "$tmp" ${lib.escapeShellArg (toString (sourceOf secret))}
      ${tool "chown"} ${toString owner.uid}:${toString group.gid} "$tmp"
      ${tool "chmod"} ${secret.mode} "$tmp"
      ${tool "mv"} -Tf "$tmp" ${lib.escapeShellArg secret.path}
      trap - EXIT
    '';

  script = pkgs.writeShellScript "nns-agenix" ''
    set -eu
    umask 077
    ${lib.concatMapStrings installSecret (lib.attrValues installed)}
  '';
in
{
  _class = "nns";

  options = {
    system.build.agenix = mkOption {
      type = types.lazyAttrsOf types.unspecified;
      default = { };
      internal = true;
      description = "Resolved agenix secrets, installer script, and rekey derivation.";
    };

    # agenix-rekey names a rekey target by `networking.hostName` when there is
    # one, so NNS must provide it for `agenix rekey` to accept this host.
    networking.hostName = mkOption {
      type = types.str;
      default = "nns";
      description = "Host name, used as the agenix-rekey target name.";
    };

    age = {
      identityPaths = mkOption {
        type = types.listOf types.str;
        default = [ "${state}/ssh_host_ed25519_key" ];
        description = ''
          Identity files on the device, tried in order. The default is the NNS
          host SSH key, which age accepts as an ed25519 identity.
        '';
      };

      secrets = mkOption {
        type = types.attrsOf (
          types.submodule (
            { name, ... }:
            {
              options = {
                rekeyFile = mkOption {
                  type = types.nullOr types.path;
                  default = null;
                  defaultText = lib.literalExpression "null";
                  description = ''
                    Repository ciphertext encrypted to the agenix-rekey master
                    identities. agenix-rekey rekeys it to this host, and the
                    rekeyed file is what the device decrypts.
                  '';
                };

                file = mkOption {
                  type = types.nullOr types.path;
                  default = null;
                  description = ''
                    Ciphertext encrypted to an identity on the device. Mutually
                    exclusive with `rekeyFile`.
                  '';
                };

                name = mkOption {
                  type = types.str;
                  default = name;
                  description = "File name of the rekeyed secret, without the .age suffix.";
                };

                path = mkOption {
                  type = types.str;
                  default = "${state}/agenix/${name}";
                  description = "Plaintext path on the device.";
                };

                owner = mkOption {
                  type = types.enum (builtins.attrNames config.accounts);
                  default = "root";
                  description = "NNS account that owns the plaintext file.";
                };

                group = mkOption {
                  type = types.enum (builtins.attrNames config.accounts);
                  default = "root";
                  description = "NNS account group of the plaintext file.";
                };

                mode = mkOption {
                  type = types.strMatching "[0-7]{3,4}";
                  default = "0400";
                  description = "Permission mode of the plaintext file.";
                };

                intermediary = mkOption {
                  type = types.bool;
                  default = false;
                  description = ''
                    Repository-only secret. It is not rekeyed, not decrypted,
                    and not installed on this host.
                  '';
                };
              };
            }
          )
        );
        default = { };
        description = "Secrets to decrypt on this host, by name.";
      };

      rekey = {
        hostPubkey = mkOption {
          type = types.coercedTo types.path (path: lib.trim (builtins.readFile path)) types.str;
          default = dummyPubkey;
          description = ''
            Recipient of the rekeyed ciphertext, as an age or ssh-ed25519 public
            key. Set this to the NNS host public key, normally
            `meta.pubkey`. The default is a placeholder that no key can decrypt.
          '';
        };

        storageMode = mkOption {
          type = types.enum [
            "local"
            "derivation"
          ];
          default = "local";
          description = ''
            How agenix-rekey stores the rekeyed ciphertext. `local` reads it
            from `localStorageDir` inside the repository. `derivation` reads it
            from `cacheDir` and copies it into the store at build time.
          '';
        };

        localStorageDir = mkOption {
          type = types.nullOr types.path;
          default = null;
          description = ''
            Directory that holds the rekeyed ciphertext for this host. It must
            be built from the flake root, so the path stays inside the
            repository.
          '';
        };

        cacheDir = mkOption {
          type = types.str;
          default = "/tmp/agenix-rekey.\"$UID\"";
          description = ''
            Bash expression that expands to the agenix-rekey cache. Only used
            with `storageMode = "derivation"`.
          '';
        };

        generatedSecretsDir = mkOption {
          type = types.nullOr types.path;
          default = null;
          description = ''
            Directory for generated secrets. NNS does not use generated
            secrets, but agenix-rekey expects this option on every rekey
            target.
          '';
        };

        secretsDir = mkOption {
          type = types.nullOr types.path;
          default = null;
          description = "Default parent of repository secrets, by secret name.";
        };

        requiredSystemFeatures = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "agenix-rekey" ];
          description = ''
            Only used when `storageMode = "derivation"`.

            Required Nix system features for the derivation that copies already
            rekeyed secrets from `cacheDir` into the store.
          '';
        };

        derivation = mkOption {
          type = types.package;
          default =
            assert lib.assertMsg (
              rekey.storageMode == "derivation"
            ) "Accessing the secrets derivation is only possible when `storageMode` is set to \"derivation\"";
            rekeyedSecrets;
          readOnly = true;
          description = ''
            Only used when `storageMode = "derivation"`.

            The derivation that contains the rekeyed secrets.
            Cannot be built directly, use `agenix rekey` instead.
          '';
        };

        forceRekeyOnSystem = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "x86_64-linux";
          description = ''
            Only used when `storageMode = "derivation"`.

            If set, force all secrets to be rekeyed on a system of the given
            architecture.
          '';
        };

        masterIdentities = mkOption {
          type =
            let
              identityPathType = types.coercedTo types.path toString types.str;
            in
            types.listOf (
              types.coercedTo identityPathType (p: if lib.isAttrs p then p else { identity = p; }) (
                types.submodule {
                  options = {
                    identity = mkOption { type = identityPathType; };
                    pubkey = mkOption {
                      type = types.nullOr (
                        types.coercedTo types.path (x: if lib.isPath x then builtins.readFile x else x) types.str
                      );
                      default = null;
                    };
                  };
                }
              )
            );
          default = [ ];
          description = ''
            The list of age identities that will be presented to `rage` when
            decrypting stored secrets to rekey them for this host. If multiple
            identities are given, they are tried in order.
          '';
          example = [
            ./secrets/my-public-yubikey-identity.txt
            {
              identity = ./password-encrypted-identity.pub;
              pubkey = "age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqs3290gq";
            }
          ];
        };

        extraEncryptionPubkeys = mkOption {
          type = types.listOf (types.coercedTo types.path toString types.str);
          default = [ ];
          description = ''
            Extra public keys for which all secrets should also be encrypted.
            When `masterIdentities` is empty, this is the complete set of
            encryption recipients.
          '';
          example = [
            ./backup-key.pub
            "age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqs3290gq"
          ];
        };

        agePlugins = mkOption {
          type = types.listOf types.package;
          default = [ pkgs.age-plugin-yubikey ];
          description = ''
            A list of plugins that should be available to rage while rekeying.
            They will be added to the PATH with lowest priority before rage is
            invoked.
          '';
        };
      };
    };
  };

  config = lib.mkIf (cfg.secrets != { }) {
    assertions = [
      {
        assertion =
          !(lib.any (secret: secret.rekeyFile != null && !secret.intermediary) (lib.attrValues cfg.secrets))
          || rekey.hostPubkey != dummyPubkey;
        message = "age.rekey.hostPubkey is still the placeholder; set it to the host public key.";
      }
    ]
    ++ lib.concatLists (
      lib.mapAttrsToList (name: secret: [
        {
          assertion = !(secret.file != null && secret.rekeyFile != null);
          message = "age.secrets.${name}: set either `file` or `rekeyFile`, not both.";
        }
        {
          assertion = secret.intermediary || secret.file != null || secret.rekeyFile != null;
          message = "age.secrets.${name}: set `file` or `rekeyFile`.";
        }
        {
          assertion = secret.rekeyFile == null || builtins.pathExists secret.rekeyFile;
          message = "age.secrets.${name}.rekeyFile does not exist: ${toString secret.rekeyFile}";
        }
        {
          assertion =
            secret.rekeyFile == null
            || secret.intermediary
            || rekey.storageMode == "derivation"
            || rekey.localStorageDir != null;
          message = "age.secrets.${name}: `rekeyFile` with local storage requires age.rekey.localStorageDir.";
        }
      ]) cfg.secrets
    );

    system.build.agenix = {
      inherit script rekeyedSecrets;
      secrets = lib.mapAttrs (_: secret: {
        inherit (secret)
          path
          owner
          group
          mode
          intermediary
          ;
        source = toString (sourceOf secret);
      }) installed;
    };

    system.services.agenix = {
      nns = {
        type = "oneshot";
        startAt = "boot";
      };
      process.argv = [ script ];
    };
  };
}
