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
    !(builtins.tryEval
      (evaluate [
        { android.enable = true; }
        module
      ]).config.system.build.toplevel.drvPath
    ).success;
  valid = evaluate [
    {
      android.enable = true;
      android.apps."com.example" = {
        permissions.camera = true;
        language = "en-US";
      };
      android.settings = {
        display.darkMode = true;
        raw.system.screen_off_timeout = 60000;
      };
    }
  ];
in
assert valid.config.system.services.android-apply.nns.type == "oneshot";
assert valid.config.system.services.android-apply.nns.startAt == "unlock";
assert
  valid.config.system.build.android.profile.android.apps."com.example".permissions.camera == true;
assert valid.config.system.build.android.profile.android.settings.display.darkMode == true;
assert
  valid.config.system.build.android.profile.android.settings.raw.system.screen_off_timeout == 60000;
assert valid.config.system.services.android-apply.process.argv == [
  "${pkgs.callPackage ../nix/nns-system/android-applier.nix { }}/bin/nns-android-apply"
  "apply"
  "--profile"
  "${valid.config.system.build.android.profileFile}"
  "--state"
  "${valid.config.system.stateDirectory}/android"
];
assert rejects { android.apps."bad name".permissions.camera = true; };
assert rejects {
  android.apps."a.b".defaultFor = [ "home" ];
  android.apps."c.d".defaultFor = [ "home" ];
};
assert rejects { android.apps."a.b".language = "not a language"; };
assert rejects { android.settings.raw.system."bad key" = 1; };
assert rejects { android.settings.display.fontScale = 3.0; };
assert rejects { android.settings.keyboard.default = "not-a-component"; };
true
