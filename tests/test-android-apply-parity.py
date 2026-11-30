#!/usr/bin/env python3
"""Compare state, exit codes, and journal handoff between the two appliers."""

import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "applier_test", Path(__file__).with_name("test-android-apply.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)

# Extend the shared Android fixture for locales, roles, and system settings.
EXTRA = r'''
if name == "cmd":
    if args[0] == "locale":
        if args[1] == "get-app-locales":
            print("Locales for com.example for user 0 are [{}]".format(state.get("locales", "")))
        else:
            state["locales"] = args[-1] if "--locales" in args else ""
            save()
        sys.exit(0)
    if args[0] == "role":
        roles = state.setdefault("roles", {})
        role = args[4]
        if args[1] == "get-role-holders":
            print("\n".join(roles.get(role, [])))
        elif args[1] == "clear-role-holders":
            roles[role] = []
            save()
        else:
            roles.setdefault(role, []).append(args[5])
            save()
        sys.exit(0)
    if args[0] == "netpolicy":
        if args[1] == "get":
            print("Restrict background status: " + ("enabled" if state.get("data_saver") else "disabled"))
        else:
            state["data_saver"] = args[-1] == "true"
            save()
        sys.exit(0)
    if args[0] == "location":
        if args[1] == "is-location-enabled":
            print("true" if state.get("location") else "false")
        else:
            state["location"] = args[2] == "true"
            save()
        sys.exit(0)
    if args[0] == "alarm":
        state["timezone"] = args[-1]
        save()
        sys.exit(0)
if name == "ime":
    if args[0] == "set":
        state["settings"]["secure/default_input_method"] = args[1]
        save()
    sys.exit(0)
if name == "appops":
    op = args[-1] if args[0] == "get" else args[-2]
    modes = list(state["appops"].get(op, ["default", "default"]))
    if args[0] == "get":
        print("Uid mode: {}: {};".format(op, modes[0]))
        print("{}: {};".format(op, modes[1]))
    else:
        modes[0 if "--uid" in args else 1] = args[-1]
        state["appops"][op] = modes
        save()
    sys.exit(0)
if name == "settings" and state.get("ignore_writes") and args[2] != "get":
    sys.exit(0)
'''


def load(path):
    return json.loads(path.read_text()) if path.exists() else None


def initial_state():
    return {
        "granted": False, "user_set": True, "user_fixed": False,
        "enabled": 1, "suspended": False, "night": "no", "battery": False,
        "links": True, "appops": {}, "density": "420", "timezone": "UTC",
        "locales": "", "roles": {}, "data_saver": False, "location": False,
        "settings": {"system/font_scale": "1.0", "system/screen_off_timeout": "30000",
                     "system/accelerometer_rotation": "0", "system/screen_brightness_mode": "0",
                     "secure/font_weight_adjustment": "0", "system/time_12_24": "12",
                     "global/auto_time": "0", "global/auto_time_zone": "0",
                     "system/system_locales": "en-US", "global/device_name": "Test",
                     "secure/default_input_method": "com.old/.IME", "system/probe": "old"},
    }


def exercise(root, programs, profile_data, *, ignore_writes=False):
    profile = root / "profile.json"
    profile.write_text(json.dumps(profile_data))
    fake = root / "android-command"
    source = fixture.FAKE.replace('if name == "dumpsys":', EXTRA + '\nif name == "dumpsys":', 1)
    source = source.replace("#!/usr/bin/env python3", f"#!{sys.executable}", 1)
    fake.write_text(source)
    fake.chmod(0o755)
    for command in ("dumpsys", "pm", "settings", "cmd", "appops", "wm", "getprop", "ime"):
        (root / command).symlink_to(fake)
    observations = []
    for index, program in enumerate(programs):
        device = root / f"device-{index}.json"
        state_dir = root / f"state-{index}"
        state = initial_state()
        state["ignore_writes"] = ignore_writes
        device.write_text(json.dumps(state))
        env = dict(os.environ, PATH=f"{root}:{Path(sys.executable).parent}:/usr/bin:/bin",
                   FAKE_STATE=str(device))
        stages = []
        for action in ("plan", "apply", "apply", "restore"):
            args = [action, "--state", str(state_dir)]
            if action != "restore":
                args += ["--profile", str(profile)]
            # Restore each journal with the other implementation to test both directions.
            selected = programs[1 - index] if action == "restore" else program
            code, output = fixture.run(selected, args, env)
            if "Traceback" in output or "panic:" in output:
                raise AssertionError(output)
            stages.append((code, load(device), load(state_dir / "journal.json")))
        observations.append(stages)
    assert observations[0] == observations[1], observations
    return observations


def check_rejections(root, program):
    """Malformed input must not restore or change a managed setting."""
    import fcntl

    valid_profile = {"schemaVersion": 1, "android": {"settings": {
        "raw": {"system": {"probe": "new"}}}}}
    valid_journal = {"apps": {}, "system": {"raw:system:probe": "old"}}
    cases = [
        ({"schemaVersion": 1, "android": {"settings": []}}, valid_journal),
        (valid_profile, {"apps": {}, "system": []}),
        (valid_profile, {"apps": {}, "system": {"raw:system:probe": 42}}),
        ({"schemaVersion": 1, "android": {"user": 1e300}}, valid_journal),
        ({"schemaVersion": 1, "android": {"settings": {
            "display": {"screenTimeout": 9223372036854776}}}}, valid_journal),
    ]
    for index, (profile_data, journal_data) in enumerate(cases):
        case = root / f"rejection-{index}"
        case.mkdir()
        profile = case / "profile.json"
        profile.write_text(json.dumps(profile_data))
        journal = case / "journal.json"
        journal.write_text(json.dumps(journal_data))
        before = journal.read_bytes()
        code, output = fixture.run(program,
            ["apply", "--profile", str(profile), "--state", str(case)],
            dict(os.environ, PATH=""))
        assert code > 0 and "panic:" not in output, (code, output)
        assert journal.read_bytes() == before, (index, output)
    case = root / "locked"
    case.mkdir()
    profile = case / "profile.json"
    profile.write_text(json.dumps(valid_profile))
    with (case / "build.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        code, output = fixture.run(program,
            ["apply", "--profile", str(profile), "--state", str(case)], dict(os.environ))
        assert code > 0, output
        assert not (case / "journal.json").exists(), output
    print("validation: malformed profiles/journals, integer bounds, held lock")


def main():
    programs = [Path(arg).resolve() for arg in sys.argv[1:3]]
    assert len(programs) == 2, "usage: test-android-apply-parity.py REFERENCE.py ZIG_BINARY"
    profiles = {
        "system": {"settings": {
            "display": {"darkMode": True, "fontScale": 1.25, "screenTimeout": 60,
                        "autoRotate": True, "autoBrightness": True, "boldText": True,
                        "density": 440},
            "time": {"format24h": True, "timeZone": "Europe/Sofia", "automatic": True,
                     "automaticTimeZone": True},
            "language": ["bg-BG", "en-US"], "deviceName": "NNS Test",
            "network": {"dataSaver": True}, "location": {"enable": True},
            "keyboard": {"default": "com.new/.IME"},
            "raw": {"system": {"probe": "new"}},
        }},
        "apps": {"apps": {"com.example": {
            "permissions": {"camera": True, "microphone": True},
            "battery": "unrestricted", "enabled": False, "paused": True,
            "openLinks": False, "language": "bg-BG", "defaultFor": ["browser"],
            "pauseIfUnused": False, "access": {"pictureInPicture": False},
        }}},
        "permission-ask": {"apps": {"com.example": {"permissions": {"camera": "ask"}}}},
        "missing-app": {"apps": {"com.missing": {"enabled": False}}},
        "bad-package": {"apps": {"not/a/package": {"enabled": False}}},
        "readback-mismatch": {"settings": {"display": {"fontScale": 1.25}}},
    }
    with tempfile.TemporaryDirectory(prefix="nns-applier-parity-") as temporary:
        root = Path(temporary)
        for name, android in profiles.items():
            case = root / name
            case.mkdir()
            stages = exercise(case, programs,
                {"schemaVersion": 1, "android": {"user": 0, **android}},
                ignore_writes=name == "readback-mismatch")
            expected = ([2, 2, 2, 0] if name == "bad-package" else
                        [0, 1, 1, 0] if name == "readback-mismatch" else [0, 0, 0, 0])
            assert [stage[0] for stage in stages[0]] == expected, (name, stages)
            print(f"parity: {name}")
        for name, profile in (("schema", {"schemaVersion": 2}),
                              ("user", {"schemaVersion": 1, "android": {"user": 10}})):
            case = root / name
            case.mkdir()
            stages = exercise(case, programs, profile)
            assert [stage[0] for stage in stages[0]] == [2, 2, 2, 0], (name, stages)
            print(f"parity: {name}")
        check_rejections(root, programs[1])
    print("android apply parity tests passed")


if __name__ == "__main__":
    main()
