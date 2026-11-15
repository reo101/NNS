{ pkgs }:
let
  evaluate =
    modules:
    import ../nix/nns-system.nix { nixpkgs = pkgs.path; } {
      system = pkgs.stdenv.hostPlatform.system;
      inherit pkgs modules;
    };
  rejects =
    module:
    !(builtins.tryEval (evaluate [ module ]).config.system.build.toplevel.drvPath).success;

  fixture = ./fixtures/secret.age;
  hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTKEY";

  # agenix-rekey local storage: first 32 characters of the digest.
  localDigest = builtins.substring 0 32 (
    builtins.hashString "sha256" (builtins.hashString "sha256" hostPubkey + builtins.hashFile "sha256" fixture)
  );

  rekeyed = evaluate [
    {
      age.rekey.hostPubkey = hostPubkey;
      age.rekey.localStorageDir = /tmp/rekeyed;
      age.secrets.demo = {
        rekeyFile = fixture;
        mode = "0440";
      };
    }
  ];

  direct = evaluate [
    {
      age.secrets.plain = {
        file = fixture;
        path = "/data/nix/var/nns/agenix/plain";
      };
    }
  ];

  derived = evaluate [
    {
      age.rekey.hostPubkey = hostPubkey;
      age.rekey.storageMode = "derivation";
      age.secrets.demo = {
        rekeyFile = fixture;
      };
    }
  ];

  intermediary = evaluate [
    {
      age.secrets.repo-only = {
        rekeyFile = fixture;
        intermediary = true;
      };
    }
  ];
in
assert rekeyed.config.system.services.agenix.nns.type == "oneshot";
assert rekeyed.config.system.services.agenix.nns.startAt == "boot";
assert rekeyed.config.system.services.agenix.process.argv != [ ];

# Local storage reads the file agenix rekey wrote for this host.
assert
  rekeyed.config.system.build.agenix.secrets.demo.source
  == "/tmp/rekeyed/${localDigest}-demo.age";
assert rekeyed.config.system.build.agenix.secrets.demo.path == "/data/nix/var/nns/agenix/demo";
assert rekeyed.config.system.build.agenix.secrets.demo.mode == "0440";
assert rekeyed.config.system.build.agenix.secrets.demo.owner == "root";

# A secret encrypted for the device is used as is.
assert direct.config.system.build.agenix.secrets.plain.source == toString fixture;
assert direct.config.system.build.agenix.secrets.plain.path == "/data/nix/var/nns/agenix/plain";

# Derivation storage resolves to the rekey derivation output.
assert
  derived.config.system.build.agenix.secrets.demo.source
  == "${derived.config.system.build.agenix.rekeyedSecrets}/demo.age";

# Intermediary secrets stay in the repository and are never installed.
assert intermediary.config.system.build.agenix.secrets == { };
assert intermediary.config.system.services ? agenix;

assert rejects {
  age.rekey.hostPubkey = hostPubkey;
  age.rekey.localStorageDir = /tmp/rekeyed;
  age.secrets.both = {
    file = fixture;
    rekeyFile = fixture;
  };
};
assert rejects {
  age.rekey.hostPubkey = hostPubkey;
  age.rekey.localStorageDir = /tmp/rekeyed;
  age.secrets.empty = { };
};
assert rejects {
  age.secrets.missing = {
    rekeyFile = ./fixtures/does-not-exist.age;
  };
};
assert rejects {
  age.rekey.hostPubkey = hostPubkey;
  age.secrets.no-storage = {
    rekeyFile = fixture;
  };
};
assert rejects {
  age.rekey.localStorageDir = /tmp/rekeyed;
  age.secrets.placeholder = {
    rekeyFile = fixture;
  };
};
assert rejects {
  age.rekey.hostPubkey = hostPubkey;
  age.secrets.bad-mode = {
    file = fixture;
    mode = "0999";
  };
};
assert rejects {
  age.secrets.bad-owner = {
    file = fixture;
    owner = "nobody-here";
  };
};
true
