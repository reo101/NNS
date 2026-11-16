# Declarative Android app and system settings for NNS.
#
# Scope: Android user 0 only. Settings are read, changed only when they
# differ, and read back. The value before the first change is kept in a
# journal and restored when the option leaves the profile. Package installation
# and backups are not part of this module yet.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkOption types;
  cfg = config.android;

  managed =
    value:
    if builtins.isAttrs value then
      lib.filterAttrs (_: item: item != null && item != { } && item != [ ]) (
        lib.mapAttrs (_: managed) value
      )
    else
      value;

  permission =
    what:
    mkOption {
      type = types.nullOr (types.either types.bool (types.enum [ "ask" ]));
      default = null;
      description = "Whether the app may use ${what}: true, false, or \"ask\".";
    };

  toggle =
    description:
    mkOption {
      type = types.nullOr types.bool;
      default = null;
      inherit description;
    };

  settingValue = types.oneOf [
    types.str
    types.int
    types.float
    types.bool
  ];

  settingsTable =
    name:
    mkOption {
      type = types.attrsOf settingValue;
      default = { };
      example = lib.literalExpression ''{ "screen_off_timeout" = 60000; }'';
      description = "${name} settings, by their Android names.";
    };

  appModule =
    { ... }:
    {
      options = {
        permissions = {
          camera = permission "the camera";
          microphone = permission "the microphone";
          location = mkOption {
            type = types.nullOr (
              types.either types.bool (
                types.enum [
                  "ask"
                  "always"
                  "whileUsing"
                ]
              )
            );
            default = null;
            description = "Location: \"always\", \"whileUsing\", false, \"ask\".";
          };
          preciseLocation = toggle "Precise location when location is allowed.";
          contacts = permission "the contacts";
          calendar = permission "the calendar";
          phone = permission "the phone";
          callLogs = permission "the call logs";
          sms = permission "SMS and MMS";
          nearbyDevices = permission "nearby devices";
          physicalActivity = permission "physical activity";
          bodySensors = permission "body sensors";
          notifications = permission "notifications";
          photosAndVideos = permission "photos and videos";
          musicAndAudio = permission "music and audio";
          files = permission "shared storage files";
          mediaLocation = permission "the location saved in media";
        };

        battery = mkOption {
          type = types.nullOr (
            types.enum [
              "unrestricted"
              "optimized"
              "restricted"
            ]
          );
          default = null;
          description = "Battery use: unrestricted, optimized, or restricted.";
        };

        access = {
          displayOverOtherApps = toggle "Display over other apps.";
          modifySystemSettings = toggle "Modify system settings.";
          installUnknownApps = toggle "Install unknown apps.";
          allFilesAccess = toggle "All files access.";
          usageAccess = toggle "Usage access.";
          alarmsAndReminders = toggle "Alarms and reminders.";
          pictureInPicture = toggle "Picture-in-picture.";
          mediaManagement = toggle "Media management.";
          fullScreenNotifications = toggle "Full-screen notifications.";
          turnScreenOn = toggle "Turn the screen on.";
          wifiControl = toggle "Wi-Fi control.";
          restrictedSettings = toggle "Restricted settings.";
        };

        pauseIfUnused = toggle "Pause the app when it is unused.";
        enabled = toggle "The app is enabled.";
        paused = toggle "The app is paused.";
        openLinks = toggle "Open the app's web links in it.";

        language = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "tr-TR";
          description = "The app's language, or \"system\".";
        };

        defaultFor = mkOption {
          type = types.listOf (
            types.enum [
              "browser"
              "dialer"
              "sms"
              "home"
              "assistant"
              "callScreening"
            ]
          );
          default = [ ];
          description = "What the app is the default app for.";
        };
      };
    };

  settingsModule =
    { ... }:
    {
      options = {
        raw = {
          system = settingsTable "Android's system";
          secure = settingsTable "Android's secure";
          global = settingsTable "Android's global";
        };

        display = {
          darkMode = toggle "Dark mode.";
          fontScale = mkOption {
            type = types.nullOr types.number;
            default = null;
            description = "Font scale, 0.5 to 2.0.";
          };
          screenTimeout = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "Seconds before the screen turns off.";
          };
          autoRotate = toggle "Rotate the screen with the phone.";
          autoBrightness = toggle "Adaptive brightness.";
          boldText = toggle "Bold text.";
          density = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "Display density in dpi.";
          };
        };

        time = {
          automatic = toggle "Take the time from the network.";
          automaticTimeZone = toggle "Take the time zone from the network.";
          format24h = toggle "Use 24-hour time.";
          timeZone = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "Europe/Istanbul";
            description = "Time zone name.";
          };
        };

        language = mkOption {
          type = types.nullOr (types.either types.str (types.listOf types.str));
          default = null;
          example = "tr-TR";
          description = "The phone's language, or languages in order.";
        };

        deviceName = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "The phone's name.";
        };

        network.dataSaver = toggle "Data Saver.";
        location.enable = toggle "Location.";

        keyboard.default = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "com.android.inputmethod.latin/.LatinIME";
          description = "Input method component to use.";
        };
      };
    };

  apps = lib.mapAttrs (_: app: managed (removeAttrs app [ "_module" ])) cfg.apps;
  settings = managed (removeAttrs cfg.settings [ "_module" ]);

  profile = {
    schemaVersion = 1;
    android = {
      inherit (cfg) user;
      inherit apps settings;
    };
  };

  profileFile = pkgs.writeText "nns-android-profile.json" (builtins.toJSON profile);
  applier = pkgs.callPackage ./android-applier.nix { };

  appNames = lib.attrNames cfg.apps;
  badAppNames = lib.filter (
    name: builtins.match "[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+" name == null
  ) appNames;

  claims = lib.concatLists (
    lib.mapAttrsToList (
      name: app:
      map (role: {
        inherit name role;
      }) app.defaultFor
    ) cfg.apps
  );
  roleClash = lib.filter (role: lib.length (lib.filter (claim: claim.role == role) claims) > 1) (
    lib.unique (map (claim: claim.role) claims)
  );

  badLanguages = lib.filter (
    name:
    let
      language = cfg.apps.${name}.language;
    in
    language != null
    && language != "system"
    && builtins.match "[a-z]{2,3}(-[A-Za-z0-9]{2,8})*" language == null
  ) appNames;

  languageTags =
    if cfg.settings.language == null then
      [ ]
    else if builtins.isString cfg.settings.language then
      [ cfg.settings.language ]
    else
      cfg.settings.language;
  badLanguageTags = lib.filter (
    tag: builtins.match "[a-z]{2,3}(-[A-Za-z0-9]{2,8})*" tag == null
  ) languageTags;

  rawKeys = lib.concatLists (
    lib.mapAttrsToList (
      table: values:
      map (key: "${table}.${key}") (
        lib.filter (key: builtins.match "[A-Za-z0-9_.:-]+" key == null) (lib.attrNames values)
      )
    ) cfg.settings.raw
  );

  inRange =
    low: high: value:
    value == null || (value >= low && value <= high);
in
{
  options.system.build.android = mkOption {
    type = types.lazyAttrsOf (types.uniq types.unspecified);
    default = { };
    internal = true;
    description = "Android profile and applier used by the android-apply service.";
  };

  options.warnings = mkOption {
    type = types.listOf types.str;
    default = [ ];
    internal = true;
    description = "Non-fatal configuration warnings.";
  };

  options.android = {
    enable = lib.mkEnableOption "declarative Android app and system settings";

    user = mkOption {
      type = types.ints.between 0 0;
      default = 0;
      readOnly = true;
      description = "Android user. Only user 0 is supported.";
    };

    apps = mkOption {
      type = types.attrsOf (types.submodule appModule);
      default = { };
      description = "Settings of installed Android apps, by package name.";
    };

    settings = mkOption {
      type = types.submodule settingsModule;
      default = { };
      description = "Android system settings.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = badAppNames == [ ];
        message = "android.apps: ${lib.concatStringsSep ", " badAppNames} is not an Android package name.";
      }
      {
        assertion = roleClash == [ ];
        message = "android.apps: more than one app is the default for ${lib.concatStringsSep ", " roleClash}.";
      }
      {
        assertion = badLanguages == [ ];
        message = "android.apps.<app>.language: ${lib.concatStringsSep ", " badLanguages} is not a language like tr-TR or system.";
      }
      {
        assertion = badLanguageTags == [ ];
        message = "android.settings.language: ${lib.concatStringsSep ", " badLanguageTags} is not a language like tr-TR.";
      }
      {
        assertion = rawKeys == [ ];
        message = "android.settings.raw: ${lib.concatStringsSep ", " rawKeys} is not a setting name.";
      }
      {
        assertion = inRange 0.5 2.0 cfg.settings.display.fontScale;
        message = "android.settings.display.fontScale is not between 0.5 and 2.0.";
      }
      {
        assertion = inRange 5 86400 cfg.settings.display.screenTimeout;
        message = "android.settings.display.screenTimeout is not between 5 and 86400 seconds.";
      }
      {
        assertion = inRange 72 1000 cfg.settings.display.density;
        message = "android.settings.display.density is not between 72 and 1000 dpi.";
      }
      {
        assertion =
          cfg.settings.keyboard.default == null
          || builtins.match "[A-Za-z][A-Za-z0-9_.]*/[A-Za-z0-9_.$]+" cfg.settings.keyboard.default != null;
        message = "android.settings.keyboard.default is not an input method component.";
      }
    ];

    warnings = lib.concatLists (
      lib.mapAttrsToList (
        name: app:
        lib.optional
          (
            app.permissions.preciseLocation != null
            && lib.elem app.permissions.location [
              null
              false
              "ask"
            ]
          )
          "android.apps.\"${name}\": preciseLocation does nothing while location is ${builtins.toJSON app.permissions.location}."
      ) cfg.apps
    );

    system.build.android = {
      inherit profile profileFile applier;
    };

    system.services.android-apply = {
      nns = {
        type = "oneshot";
        startAt = "unlock";
      };
      process.argv = [
        "${applier}/bin/nns-android-apply"
        "apply"
        "--profile"
        "${profileFile}"
        "--state"
        "${config.system.stateDirectory}/android"
      ];
    };
  };
}
