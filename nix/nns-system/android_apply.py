#!/usr/bin/env python3
"""Apply a small, explicit Android profile for NNS.

This is the settings-only first slice. It does not install apps. It manages
Android user 0 only. Every write is read back. The value from before the first
change is kept in a journal and restored when the option leaves the profile.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

SCHEMA_VERSION = 1
ANDROID_USER = "0"

ALLOW = "1,1,0"
DENY = "0,1,1"
ASK = "0,0,0"

COARSE = "android.permission.ACCESS_COARSE_LOCATION"
FINE = "android.permission.ACCESS_FINE_LOCATION"
BACKGROUND = "android.permission.ACCESS_BACKGROUND_LOCATION"

PERMISSION_GROUPS = {
    "camera": ["android.permission.CAMERA"],
    "microphone": ["android.permission.RECORD_AUDIO"],
    "contacts": [
        "android.permission.READ_CONTACTS",
        "android.permission.WRITE_CONTACTS",
        "android.permission.GET_ACCOUNTS",
    ],
    "calendar": [
        "android.permission.READ_CALENDAR",
        "android.permission.WRITE_CALENDAR",
    ],
    "phone": [
        "android.permission.READ_PHONE_STATE",
        "android.permission.READ_PHONE_NUMBERS",
        "android.permission.CALL_PHONE",
        "android.permission.ANSWER_PHONE_CALLS",
        "android.permission.USE_SIP",
        "android.permission.ACCEPT_HANDOVER",
        "com.android.voicemail.permission.ADD_VOICEMAIL",
    ],
    "callLogs": [
        "android.permission.READ_CALL_LOG",
        "android.permission.WRITE_CALL_LOG",
        "android.permission.PROCESS_OUTGOING_CALLS",
    ],
    "sms": [
        "android.permission.SEND_SMS",
        "android.permission.RECEIVE_SMS",
        "android.permission.READ_SMS",
        "android.permission.RECEIVE_WAP_PUSH",
        "android.permission.RECEIVE_MMS",
        "android.permission.READ_CELL_BROADCASTS",
    ],
    "nearbyDevices": [
        "android.permission.BLUETOOTH_SCAN",
        "android.permission.BLUETOOTH_CONNECT",
        "android.permission.BLUETOOTH_ADVERTISE",
        "android.permission.NEARBY_WIFI_DEVICES",
        "android.permission.UWB_RANGING",
        "android.permission.RANGING",
    ],
    "physicalActivity": ["android.permission.ACTIVITY_RECOGNITION"],
    "bodySensors": [
        "android.permission.BODY_SENSORS",
        "android.permission.BODY_SENSORS_BACKGROUND",
        "android.permission.health.READ_HEART_RATE",
        "android.permission.health.READ_HEALTH_DATA_IN_BACKGROUND",
    ],
    "notifications": ["android.permission.POST_NOTIFICATIONS"],
    "photosAndVideos": [
        "android.permission.READ_MEDIA_IMAGES",
        "android.permission.READ_MEDIA_VIDEO",
        "android.permission.READ_MEDIA_VISUAL_USER_SELECTED",
    ],
    "musicAndAudio": ["android.permission.READ_MEDIA_AUDIO"],
    "files": [
        "android.permission.READ_EXTERNAL_STORAGE",
        "android.permission.WRITE_EXTERNAL_STORAGE",
    ],
    "mediaLocation": ["android.permission.ACCESS_MEDIA_LOCATION"],
}

ACCESS_OPS = {
    "displayOverOtherApps": ("SYSTEM_ALERT_WINDOW", "android.permission.SYSTEM_ALERT_WINDOW"),
    "modifySystemSettings": ("WRITE_SETTINGS", "android.permission.WRITE_SETTINGS"),
    "installUnknownApps": ("REQUEST_INSTALL_PACKAGES", "android.permission.REQUEST_INSTALL_PACKAGES"),
    "allFilesAccess": ("MANAGE_EXTERNAL_STORAGE", "android.permission.MANAGE_EXTERNAL_STORAGE"),
    "usageAccess": ("GET_USAGE_STATS", "android.permission.PACKAGE_USAGE_STATS"),
    "alarmsAndReminders": ("SCHEDULE_EXACT_ALARM", "android.permission.SCHEDULE_EXACT_ALARM"),
    "pictureInPicture": ("PICTURE_IN_PICTURE", None),
    "mediaManagement": ("MANAGE_MEDIA", "android.permission.MANAGE_MEDIA"),
    "fullScreenNotifications": ("USE_FULL_SCREEN_INTENT", "android.permission.USE_FULL_SCREEN_INTENT"),
    "turnScreenOn": ("TURN_SCREEN_ON", "android.permission.TURN_SCREEN_ON"),
    "wifiControl": ("CHANGE_WIFI_STATE", "android.permission.CHANGE_WIFI_STATE"),
    "restrictedSettings": ("ACCESS_RESTRICTED_SETTINGS", None),
}

ALLOWED_BY_DEFAULT = {
    "RUN_ANY_IN_BACKGROUND",
    "AUTO_REVOKE_PERMISSIONS_IF_UNUSED",
    "PICTURE_IN_PICTURE",
    "CHANGE_WIFI_STATE",
}

ROLES = {
    "browser": "android.app.role.BROWSER",
    "dialer": "android.app.role.DIALER",
    "sms": "android.app.role.SMS",
    "home": "android.app.role.HOME",
    "assistant": "android.app.role.ASSISTANT",
    "callScreening": "android.app.role.CALL_SCREENING",
}

PACKAGE_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+$")
RAW_KEY_RE = re.compile(r"^[A-Za-z0-9_.:-]+$")


class Dump:
    def __init__(self, requested, runtime, enabled, suspended):
        self.requested = requested
        self.runtime = runtime
        self.enabled = enabled
        self.suspended = suspended


class Change:
    def __init__(self, scope, app, key, label, current, wanted, restore=False):
        self.scope = scope
        self.app = app
        self.key = key
        self.label = label
        self.current = current
        self.wanted = wanted
        self.restore = restore


class Applier:
    def __init__(self, profile_path, state_dir, dry_run=False):
        self.profile_path = profile_path
        self.state = Path(state_dir)
        self.dry_run = dry_run
        self.profile = {}
        self.android = {}
        self.journal = {"apps": {}, "system": {}}
        self.changes = []
        self.failures = []
        self.warnings = []
        self.dumps = {}
        self._lock = None

        self.state.mkdir(parents=True, exist_ok=True)
        os.chmod(self.state, 0o700)
        self.journal_path = self.state / "journal.json"
        self.lock_path = self.state / "build.lock"

        if profile_path is not None:
            self.profile = json.loads(Path(profile_path).read_text())
            self.android = self.profile.get("android", {})
        if self.journal_path.is_file():
            loaded = json.loads(self.journal_path.read_text())
            self.journal["apps"] = loaded.get("apps", {})
            self.journal["system"] = loaded.get("system", {})

    def acquire(self):
        self._lock = self.lock_path.open("w")
        try:
            fcntl.flock(self._lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self._lock.close()
            self._lock = None
            raise SystemExit("another Android apply is running")

    def release(self):
        if self._lock is not None:
            fcntl.flock(self._lock, fcntl.LOCK_UN)
            self._lock.close()
            self._lock = None

    def run(self, *args):
        try:
            result = subprocess.run(args, capture_output=True, text=True)
        except FileNotFoundError:
            return 127, f"{args[0]}: not found"
        return result.returncode, (result.stdout or "") + (result.stderr or "")

    def command(self, *args):
        return self.run(*args)[1]

    def settings_get(self, table, key):
        rc, out = self.run("settings", "--user", ANDROID_USER, "get", table, key)
        value = out.strip()
        if rc != 0 or value in ("", "null"):
            return None
        return value

    def settings_put(self, table, key, value):
        if value is None:
            return self.run("settings", "--user", ANDROID_USER, "delete", table, key)[0] == 0
        return self.run("settings", "--user", ANDROID_USER, "put", table, key, str(value))[0] == 0

    def dump(self, app):
        if app in self.dumps:
            return self.dumps[app]
        rc, text = self.run("dumpsys", "package", app)
        if rc != 0 or f"Package [{app}]" not in text:
            self.dumps[app] = None
            return None

        requested = set()
        runtime = {}
        enabled = 0
        suspended = False
        installed = False
        apk = True
        user = -1
        section = None
        section_indent = 0
        in_packages = False

        for raw in text.splitlines():
            line = raw.strip()
            if not line:
                continue
            if not in_packages:
                if line == "Packages:":
                    in_packages = True
                continue
            if line.startswith("Hidden system packages:"):
                break
            indent = len(raw) - len(raw.lstrip())
            if section is not None and indent <= section_indent:
                section = None

            if section == "requested":
                requested.add(line.split(":", 1)[0].strip())
            elif section == "runtime":
                match = re.match(r"([\w.]+): granted=(true|false)(?:, flags=\[ ?(.*?) ?\])?", line)
                if match:
                    flags = set((match.group(3) or "").split("|"))
                    runtime[match.group(1)] = (
                        match.group(2) == "true",
                        "USER_SET" in flags,
                        "USER_FIXED" in flags,
                    )
            else:
                if line == "pkg=null":
                    apk = False
                elif line == "requested permissions:":
                    section = "requested"
                    section_indent = indent
                elif line == "runtime permissions:" and user == 0:
                    section = "runtime"
                    section_indent = indent
                elif line.startswith("User "):
                    match = re.match(r"User (\d+):", line)
                    if match:
                        user = int(match.group(1))
                        if user == 0 and "installed=" in line:
                            installed = bool(re.search(r"\binstalled=true\b", line))
                            match_enabled = re.search(r"\benabled=(\d+)", line)
                            enabled = int(match_enabled.group(1)) if match_enabled else 0
                            suspended = bool(re.search(r"\bsuspended=true\b", line))

        if not installed or not apk:
            self.dumps[app] = None
            return None
        dump = Dump(requested, runtime, enabled, suspended)
        self.dumps[app] = dump
        return dump

    def battery_whitelist(self):
        user = set()
        system = set()
        for line in self.command("cmd", "deviceidle", "whitelist").splitlines():
            parts = line.strip().split(",")
            if len(parts) < 2:
                continue
            if parts[0] == "user":
                user.add(parts[1])
            elif parts[0] == "system":
                system.add(parts[1])
        return user, system

    def appops_get(self, app, op):
        rc, text = self.run("appops", "get", app, op)
        if rc != 0 or "Unknown operation" in text or "Error" in text:
            return None
        uid_mode = "default"
        package_mode = "default"
        for line in text.splitlines():
            line = line.strip()
            if line.startswith(f"Uid mode: {op}:"):
                uid_mode = line.removeprefix(f"Uid mode: {op}:").split(";", 1)[0].strip()
            elif line.startswith(f"{op}:"):
                package_mode = line.removeprefix(f"{op}:").split(";", 1)[0].strip()
        return uid_mode, package_mode

    def appops_set(self, app, op, uid_mode, package_mode):
        uid_ok = self.run("appops", "set", "--uid", app, op, uid_mode)[0] == 0
        package_ok = self.run("appops", "set", app, op, package_mode)[0] == 0
        return uid_ok and package_ok

    def opens_links(self, app):
        text = self.command("pm", "get-app-links", "--user", ANDROID_USER, app)
        match = re.search(r"link handling allowed: (true|false)", text, re.IGNORECASE)
        return None if match is None else match.group(1).lower() == "true"

    def app_languages(self, app):
        text = self.command("cmd", "locale", "get-app-locales", app, "--user", ANDROID_USER)
        inside = text.split("[", 1)[1].split("]", 1)[0] if "[" in text else ""
        tags = [item.strip().replace("_", "-") for item in inside.split(",")]
        return ",".join(tag for tag in tags if tag)

    def role_holders(self, role):
        text = self.command("cmd", "role", "get-role-holders", "--user", ANDROID_USER, role)
        holders = []
        for line in text.splitlines():
            for item in re.findall(r"[A-Za-z][A-Za-z0-9_.]*", line):
                if item.startswith("android.app.role."):
                    continue
                if PACKAGE_RE.match(item):
                    holders.append(item)
        return ",".join(sorted(set(holders)))

    def permission_state(self, value):
        if value is True:
            return ALLOW
        if value is False:
            return DENY
        return ASK

    def app_wants(self, app, settings, dump):
        wants = {}

        permissions = settings.get("permissions", {})
        for group, members in PERMISSION_GROUPS.items():
            if group not in permissions:
                continue
            state = self.permission_state(permissions[group])
            for permission in members:
                if permission not in dump.requested:
                    if state == ALLOW:
                        self.warnings.append(f"{app}: does not ask for {group}, so permissions.{group} is left out")
                    continue
                wants[f"perm:{permission}"] = (f"permissions.{group}", state)

        if "location" in permissions:
            location = permissions["location"]
            precise = permissions.get("preciseLocation")
            if location is False:
                foreground, background = DENY, DENY
            elif location == "ask":
                foreground, background = ASK, ASK
            elif location == "always":
                foreground, background = ALLOW, ALLOW
            else:
                foreground, background = ALLOW, DENY
            fine = DENY if foreground == ALLOW and precise is False else foreground
            for permission, state in (
                (COARSE, foreground),
                (FINE, fine),
                (BACKGROUND, background),
            ):
                if permission in dump.requested:
                    wants[f"perm:{permission}"] = ("permissions.location", state)
                elif state == ALLOW:
                    self.warnings.append(f"{app}: does not ask for {permission.rsplit('.', 1)[-1]}, so it is left out")

        battery = settings.get("battery")
        if battery is not None:
            user, system = self.battery_whitelist()
            if app in system and battery != "unrestricted":
                self.failures.append(f"{app}: the system keeps it unrestricted, so battery cannot be {battery}")
            else:
                wants["battery"] = ("battery", "1" if battery == "unrestricted" else "0")

        access = settings.get("access", {})
        for option, allowed in access.items():
            entry = ACCESS_OPS.get(option)
            if entry is None:
                continue
            op, permission = entry
            if permission is not None and permission not in dump.requested:
                if allowed:
                    self.warnings.append(f"{app}: does not ask for {permission.rsplit('.', 1)[-1]}, so access.{option} is left out")
                continue
            if self.appops_get(app, op) is None:
                self.warnings.append(f"{app}: this Android has no {op}, so access.{option} is left out")
                continue
            wants[f"op:{op}"] = (f"access.{option}", "allow,allow" if allowed else "deny,deny")

        pause = settings.get("pauseIfUnused")
        if pause is not None:
            op = "AUTO_REVOKE_PERMISSIONS_IF_UNUSED"
            if self.appops_get(app, op) is not None:
                wants[f"op:{op}"] = ("pauseIfUnused", "allow,allow" if pause else "ignore,ignore")

        enabled = settings.get("enabled")
        if enabled is not None:
            wants["enabled"] = ("enabled", "1" if enabled else "3")

        paused = settings.get("paused")
        if paused is not None:
            wants["suspended"] = ("paused", "1" if paused else "0")

        open_links = settings.get("openLinks")
        if open_links is not None:
            if self.opens_links(app) is None:
                if open_links:
                    self.warnings.append(f"{app}: supports no web links, so openLinks is left out")
            else:
                wants["links"] = ("openLinks", "1" if open_links else "0")

        language = settings.get("language")
        if language is not None:
            wants["language"] = ("language", "" if language == "system" else language)

        for role_name in settings.get("defaultFor", []):
            role = ROLES.get(role_name)
            if role is not None:
                wants[f"role:{role}"] = (f"defaultFor {role_name}", app)

        return wants

    def system_wants(self, settings):
        wants = {}

        raw = settings.get("raw", {})
        for table in ("system", "secure", "global"):
            for key, value in raw.get(table, {}).items():
                state = "1" if value is True else "0" if value is False else str(value)
                wants[f"raw:{table}:{key}"] = (f"raw.{table}.{key}", state)

        display = settings.get("display", {})
        if "darkMode" in display:
            wants["darkMode"] = ("display.darkMode", "yes" if display["darkMode"] else "no")
        if "fontScale" in display:
            wants["fontScale"] = ("display.fontScale", str(display["fontScale"]))
        if "screenTimeout" in display:
            wants["screenTimeout"] = ("display.screenTimeout", str(int(display["screenTimeout"]) * 1000))
        if "autoRotate" in display:
            wants["autoRotate"] = ("display.autoRotate", "1" if display["autoRotate"] else "0")
        if "autoBrightness" in display:
            wants["autoBrightness"] = ("display.autoBrightness", "1" if display["autoBrightness"] else "0")
        if "boldText" in display:
            wants["boldText"] = ("display.boldText", "300" if display["boldText"] else "0")
        if "density" in display:
            wants["density"] = ("display.density", str(display["density"]))

        time_settings = settings.get("time", {})
        if "format24h" in time_settings:
            wants["format24h"] = ("time.format24h", "24" if time_settings["format24h"] else "12")
        if "timeZone" in time_settings:
            wants["timeZone"] = ("time.timeZone", time_settings["timeZone"])
        if "automatic" in time_settings:
            wants["automatic"] = ("time.automatic", "1" if time_settings["automatic"] else "0")
        if "automaticTimeZone" in time_settings:
            wants["automaticTimeZone"] = ("time.automaticTimeZone", "1" if time_settings["automaticTimeZone"] else "0")

        if "language" in settings:
            language = settings["language"]
            tags = language if isinstance(language, list) else [language]
            wants["language"] = ("language", ",".join(tags))

        if "deviceName" in settings:
            wants["deviceName"] = ("deviceName", settings["deviceName"])

        network = settings.get("network", {})
        if "dataSaver" in network:
            wants["dataSaver"] = ("network.dataSaver", "true" if network["dataSaver"] else "false")

        location = settings.get("location", {})
        if "enable" in location:
            wants["location"] = ("location.enable", "true" if location["enable"] else "false")

        keyboard = settings.get("keyboard", {})
        if "default" in keyboard:
            wants["keyboard"] = ("keyboard.default", keyboard["default"])

        return wants

    def read_state(self, scope, app, key):
        if scope == "apps":
            if key.startswith("perm:"):
                dump = self.dump(app)
                permission = dump.runtime.get(key.removeprefix("perm:")) if dump else None
                if permission is None:
                    return None
                return ",".join("1" if value else "0" for value in permission)
            if key.startswith("op:"):
                state = self.appops_get(app, key.removeprefix("op:"))
                return None if state is None else f"{state[0]},{state[1]}"
            if key == "battery":
                user, _ = self.battery_whitelist()
                return "1" if app in user else "0"
            if key == "enabled":
                dump = self.dump(app)
                return None if dump is None else str(dump.enabled)
            if key == "suspended":
                dump = self.dump(app)
                return None if dump is None else "1" if dump.suspended else "0"
            if key == "links":
                value = self.opens_links(app)
                return None if value is None else "1" if value else "0"
            if key == "language":
                return self.app_languages(app)
            if key.startswith("role:"):
                return self.role_holders(key.removeprefix("role:"))
            return None

        if key.startswith("raw:"):
            _, table, name = key.split(":", 2)
            return self.settings_get(table, name)
        if key == "darkMode":
            text = self.command("cmd", "uimode", "night")
            match = re.search(r"Night mode: (yes|no)", text)
            return None if match is None else match.group(1)
        if key == "fontScale":
            return self.settings_get("system", "font_scale")
        if key == "screenTimeout":
            return self.settings_get("system", "screen_off_timeout")
        if key == "autoRotate":
            return self.settings_get("system", "accelerometer_rotation")
        if key == "autoBrightness":
            return self.settings_get("system", "screen_brightness_mode")
        if key == "boldText":
            return self.settings_get("secure", "font_weight_adjustment")
        if key == "density":
            text = self.command("wm", "density")
            match = re.search(r"Override density: (\d+)", text)
            return None if match is None else match.group(1)
        if key == "format24h":
            return self.settings_get("system", "time_12_24")
        if key == "timeZone":
            return self.command("getprop", "persist.sys.timezone").strip() or None
        if key == "automatic":
            return self.settings_get("global", "auto_time")
        if key == "automaticTimeZone":
            return self.settings_get("global", "auto_time_zone")
        if key == "language":
            return self.settings_get("system", "system_locales")
        if key == "deviceName":
            return self.settings_get("global", "device_name")
        if key == "dataSaver":
            text = self.command("cmd", "netpolicy", "get", "restrict-background")
            match = re.search(r"status: (enabled|disabled)", text)
            return None if match is None else "true" if match.group(1) == "enabled" else "false"
        if key == "location":
            return self.command("cmd", "location", "is-location-enabled", "--user", ANDROID_USER).strip() or None
        if key == "keyboard":
            return self.settings_get("secure", "default_input_method")
        return None

    def write_state(self, scope, app, key, state):
        if scope == "apps":
            self.dumps.pop(app, None)
            if key.startswith("perm:"):
                permission = key.removeprefix("perm:")
                granted, user_set, user_fixed = state.split(",")
                self.run("pm", "clear-permission-flags", "--user", ANDROID_USER, app, permission, "user-fixed")
                ok = self.run("pm", "grant" if granted == "1" else "revoke", "--user", ANDROID_USER, app, permission)[0] == 0
                flags = []
                if user_set == "1":
                    flags.append("user-set")
                if user_fixed == "1":
                    flags.append("user-fixed")
                clear = []
                if user_set != "1":
                    clear.append("user-set")
                if user_fixed != "1":
                    clear.append("user-fixed")
                if flags:
                    self.run("pm", "set-permission-flags", "--user", ANDROID_USER, app, permission, *flags)
                if clear:
                    self.run("pm", "clear-permission-flags", "--user", ANDROID_USER, app, permission, *clear)
                return ok
            if key.startswith("op:"):
                uid_mode, package_mode = state.split(",", 1)
                return self.appops_set(app, key.removeprefix("op:"), uid_mode, package_mode)
            if key == "battery":
                return self.run("cmd", "deviceidle", "whitelist", ("+" if state == "1" else "-") + app)[0] == 0
            if key == "enabled":
                if state in ("0", "1"):
                    return self.run("pm", "enable", app)[0] == 0
                if state == "2":
                    return self.run("pm", "disable", "--user", ANDROID_USER, app)[0] == 0
                return self.run("pm", "disable-user", "--user", ANDROID_USER, app)[0] == 0
            if key == "suspended":
                return self.run("pm", "suspend" if state == "1" else "unsuspend", "--user", ANDROID_USER, app)[0] == 0
            if key == "links":
                return self.run(
                    "pm", "set-app-links-allowed", "--user", ANDROID_USER, "--package", app,
                    "true" if state == "1" else "false",
                )[0] == 0
            if key == "language":
                args = ["cmd", "locale", "set-app-locales", app, "--user", ANDROID_USER]
                if state:
                    args += ["--locales", state]
                return self.run(*args)[0] == 0
            if key.startswith("role:"):
                role = key.removeprefix("role:")
                self.run("cmd", "role", "clear-role-holders", "--user", ANDROID_USER, role)
                for holder in [item for item in state.split(",") if item]:
                    self.run("cmd", "role", "add-role-holder", "--user", ANDROID_USER, role, holder)
                return True
            return False

        if state is None:
            if key.startswith("raw:"):
                _, table, name = key.split(":", 2)
                return self.settings_put(table, name, None)
            if key in (
                "fontScale", "screenTimeout", "autoRotate", "autoBrightness", "boldText",
                "format24h", "automatic", "automaticTimeZone", "language", "deviceName",
            ):
                tables = {
                    "fontScale": ("system", "font_scale"),
                    "screenTimeout": ("system", "screen_off_timeout"),
                    "autoRotate": ("system", "accelerometer_rotation"),
                    "autoBrightness": ("system", "screen_brightness_mode"),
                    "boldText": ("secure", "font_weight_adjustment"),
                    "format24h": ("system", "time_12_24"),
                    "automatic": ("global", "auto_time"),
                    "automaticTimeZone": ("global", "auto_time_zone"),
                    "language": ("system", "system_locales"),
                    "deviceName": ("global", "device_name"),
                }
                return self.settings_put(*tables[key], None)
            if key == "density":
                return self.run("wm", "density", "reset")[0] == 0
            return True
        if key.startswith("raw:"):
            _, table, name = key.split(":", 2)
            return self.settings_put(table, name, state)
        if key == "darkMode":
            return self.run("cmd", "uimode", "night", state)[0] == 0
        if key == "fontScale":
            return self.settings_put("system", "font_scale", state)
        if key == "screenTimeout":
            return self.settings_put("system", "screen_off_timeout", state)
        if key == "autoRotate":
            return self.settings_put("system", "accelerometer_rotation", state)
        if key == "autoBrightness":
            return self.settings_put("system", "screen_brightness_mode", state)
        if key == "boldText":
            return self.settings_put("secure", "font_weight_adjustment", state)
        if key == "density":
            return self.run("wm", "density", state)[0] == 0
        if key == "format24h":
            return self.settings_put("system", "time_12_24", state)
        if key == "timeZone":
            return self.run("cmd", "alarm", "set-timezone", state)[0] == 0
        if key == "automatic":
            return self.settings_put("global", "auto_time", state)
        if key == "automaticTimeZone":
            return self.settings_put("global", "auto_time_zone", state)
        if key == "language":
            return self.settings_put("system", "system_locales", state)
        if key == "deviceName":
            return self.settings_put("global", "device_name", state)
        if key == "dataSaver":
            return self.run("cmd", "netpolicy", "set", "restrict-background", state)[0] == 0
        if key == "location":
            return self.run("cmd", "location", "set-location-enabled", state, "--user", ANDROID_USER)[0] == 0
        if key == "keyboard":
            return (
                self.run("ime", "enable", state)[0] == 0
                and self.run("ime", "set", state)[0] == 0
            )
        return False

    def read_back(self, scope, app, key):
        for _ in range(6):
            value = self.read_state(scope, app, key)
            if value is not None:
                return value
            time.sleep(0.5)
        return None

    def remember(self, scope, app, key, state):
        if scope == "apps" and state is None:
            return
        if scope == "apps":
            entries = self.journal["apps"].setdefault(app, {})
        else:
            entries = self.journal["system"]
        if key not in entries:
            entries[key] = state
            self.save_journal()

    def forget(self, scope, app, key):
        if scope == "apps":
            entries = self.journal["apps"].get(app)
            if entries is None:
                return
            entries.pop(key, None)
            if not entries:
                self.journal["apps"].pop(app, None)
        else:
            self.journal["system"].pop(key, None)
        self.save_journal()

    def save_journal(self):
        temporary = self.journal_path.with_suffix(".json.new")
        temporary.write_text(json.dumps(self.journal, indent=2, sort_keys=True) + "\n")
        os.chmod(temporary, 0o600)
        os.replace(temporary, self.journal_path)

    def plan(self):
        self.changes = []
        self.failures = []
        self.warnings = []
        self.dumps = {}

        apps = self.android.get("apps", {})
        for app in sorted(set(apps) | set(self.journal["apps"])):
            settings = apps.get(app, {}) or {}
            if not PACKAGE_RE.match(app):
                self.failures.append(f"{app}: not an Android package name")
                continue
            dump = self.dump(app)
            if dump is None:
                if settings:
                    self.warnings.append(f"{app}: not installed for user {ANDROID_USER}, so its settings are left out")
                continue
            wants = self.app_wants(app, settings, dump) if settings else {}
            for key in sorted(wants):
                label, wanted = wants[key]
                current = self.read_state("apps", app, key)
                if current != wanted:
                    self.changes.append(Change("apps", app, key, label, current, wanted))
            for key in sorted(self.journal["apps"].get(app, {})):
                if key not in wants:
                    self.changes.append(
                        Change("apps", app, key, key, self.journal["apps"][app][key], None, restore=True)
                    )

        settings = self.android.get("settings", {})
        wants = self.system_wants(settings)
        for key in sorted(wants):
            label, wanted = wants[key]
            current = self.read_state("system", None, key)
            if current != wanted:
                self.changes.append(Change("system", None, key, label, current, wanted))
        for key in sorted(self.journal["system"]):
            if key not in wants:
                self.changes.append(
                    Change("system", None, key, key, self.journal["system"][key], None, restore=True)
                )

        return 2 if self.failures else 0

    def print_plan(self):
        if self.changes:
            print("Android changes:")
            for change in self.changes:
                if change.restore:
                    print(f"  {change.scope} {change.app or ''} {change.label}: back to {change.current}")
                else:
                    print(f"  {change.scope} {change.app or ''} {change.label}: {change.current} -> {change.wanted}")
        else:
            print("Android: nothing to change")
        for warning in self.warnings:
            print(f"WARN {warning}")
        for failure in self.failures:
            print(f"FAIL {failure}")

    def apply_change(self, change):
        if change.restore:
            original = (
                self.journal["apps"].get(change.app, {}).get(change.key)
                if change.scope == "apps"
                else self.journal["system"].get(change.key)
            )
            if not self.write_state(change.scope, change.app, change.key, original):
                print(f"FAIL {change.scope} {change.app or ''} {change.label}: could not restore {original}")
                return 1
            after = self.read_back(change.scope, change.app, change.key)
            if after == original:
                self.forget(change.scope, change.app, change.key)
                print(f"OK {change.scope} {change.app or ''} {change.label}: back to {original}")
                return 0
            print(f"FAIL {change.scope} {change.app or ''} {change.label}: reads {after}, wanted {original}")
            return 1

        current = self.read_state(change.scope, change.app, change.key)
        if current == change.wanted:
            return 0
        self.remember(change.scope, change.app, change.key, current)
        if not self.write_state(change.scope, change.app, change.key, change.wanted):
            print(f"FAIL {change.scope} {change.app or ''} {change.label}: write failed")
            return 1
        after = self.read_back(change.scope, change.app, change.key)
        if after == change.wanted:
            print(f"OK {change.scope} {change.app or ''} {change.label}: {current} -> {change.wanted}")
            return 0
        print(f"FAIL {change.scope} {change.app or ''} {change.label}: reads {after}, wanted {change.wanted}")
        return 1

    def apply(self):
        status = self.plan()
        self.print_plan()
        if status != 0:
            return status
        if self.dry_run:
            return 0
        failed = 0
        for change in self.changes:
            failed += self.apply_change(change)
        return 1 if failed else 0

    def restore(self):
        failed = 0
        for app in sorted(self.journal["apps"]):
            for key in sorted(self.journal["apps"][app]):
                if self.dump(app) is None:
                    self.forget("apps", app, key)
                    continue
                failed += self.apply_change(
                    Change("apps", app, key, key, self.journal["apps"][app][key], None, restore=True)
                )
        for key in sorted(self.journal["system"]):
            failed += self.apply_change(
                Change("system", None, key, key, self.journal["system"][key], None, restore=True)
            )
        return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(prog="nns-android-apply")
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("apply", "plan"):
        command = sub.add_parser(name)
        command.add_argument("--profile", required=True)
        command.add_argument("--state", required=True)
        command.add_argument("--dry-run", action="store_true")
    restore = sub.add_parser("restore")
    restore.add_argument("--state", required=True)
    args = parser.parse_args()

    applier = Applier(
        getattr(args, "profile", None),
        args.state,
        dry_run=getattr(args, "dry_run", False) or args.command == "plan",
    )
    applier.acquire()
    try:
        if args.command == "restore":
            return applier.restore()
        if applier.profile.get("schemaVersion") != SCHEMA_VERSION:
            print("FAIL profile schemaVersion is not 1")
            return 2
        if int(applier.android.get("user", 0)) != 0:
            print("FAIL only Android user 0 is supported")
            return 2
        return applier.apply()
    finally:
        applier.release()


if __name__ == "__main__":
    sys.exit(main())
