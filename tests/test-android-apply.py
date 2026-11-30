#!/usr/bin/env python3
"""Host test for the NNS Android settings applier.

The test uses fake Android commands. It checks planning, applying, reading
back, the journal, idempotence, and restore-on-removal.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

FAKE = r'''#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

state_path = Path(os.environ["FAKE_STATE"])
state = json.loads(state_path.read_text()) if state_path.is_file() else {}
for key, value in {
    "granted": False,
    "user_set": True,
    "user_fixed": False,
    "enabled": 0,
    "suspended": False,
    "night": "no",
    "battery": False,
    "links": True,
    "settings": {},
    "appops": {},
    "density": None,
    "timezone": "",
}.items():
    state.setdefault(key, value)

def save():
    state_path.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n")

name = Path(sys.argv[0]).name
args = sys.argv[1:]

if name == "dumpsys":
    package = args[1] if len(args) > 1 else ""
    if package != "com.example":
        print(f"Package [{package}] not found")
        sys.exit(0)
    flags = []
    if state["user_set"]:
        flags.append("USER_SET")
    if state["user_fixed"]:
        flags.append("USER_FIXED")
    print("Packages:")
    print("  Package [com.example]")
    print("    requested permissions:")
    print("      android.permission.CAMERA")
    print(
        "    User 0: installed=true enabled={} suspended={}".format(
            state["enabled"], "true" if state["suspended"] else "false"
        )
    )
    print("      runtime permissions:")
    print(
        "        android.permission.CAMERA: granted={}, flags=[ {} ]".format(
            "true" if state["granted"] else "false", "|".join(flags)
        )
    )
    sys.exit(0)

if name == "pm":
    if args[0] == "grant":
        state["granted"] = True
    elif args[0] == "revoke":
        state["granted"] = False
    elif args[0] == "set-permission-flags":
        for flag in args:
            if flag == "user-set":
                state["user_set"] = True
            elif flag == "user-fixed":
                state["user_fixed"] = True
    elif args[0] == "clear-permission-flags":
        for flag in args:
            if flag == "user-set":
                state["user_set"] = False
            elif flag == "user-fixed":
                state["user_fixed"] = False
    elif args[0] == "enable":
        state["enabled"] = 1
    elif args[0] == "disable":
        state["enabled"] = 2
    elif args[0] == "disable-user":
        state["enabled"] = 3
    elif args[0] == "suspend":
        state["suspended"] = True
    elif args[0] == "unsuspend":
        state["suspended"] = False
    elif args[0] == "get-app-links":
        print("link handling allowed: {}".format("true" if state["links"] else "false"))
    elif args[0] == "set-app-links-allowed":
        state["links"] = args[-1] == "true"
    elif args[0] == "list":
        print("package:com.example uid:10000")
    save()
    sys.exit(0)

if name == "settings":
    action = args[2]
    table = args[3]
    key = args[4]
    name = f"{table}/{key}"
    if action == "get":
        print(state["settings"].get(name, "null"))
    elif action == "put":
        state["settings"][name] = args[5]
        save()
    elif action == "delete":
        state["settings"].pop(name, None)
        save()
    sys.exit(0)

if name == "cmd":
    if args[0] == "uimode" and args[1] == "night":
        if len(args) > 2:
            state["night"] = args[2]
            save()
        else:
            print("Night mode: {}".format(state["night"]))
        sys.exit(0)
    if args[0] == "deviceidle" and args[1] == "whitelist":
        if len(args) > 2:
            state["battery"] = args[2].startswith("+")
            save()
        else:
            if state["battery"]:
                print("user,com.example")
        sys.exit(0)
    print("unsupported cmd: {}".format(" ".join(args)))
    sys.exit(1)

if name == "appops":
    op = args[2]
    if args[0] == "get":
        uid, package = state["appops"].get(op, ("default", "default"))
        print("Uid mode: {}: {};".format(op, uid))
        print("{}: {};".format(op, package))
    else:
        state["appops"][op] = (args[-2], args[-1])
        save()
    sys.exit(0)

if name == "wm":
    if args and args[0] == "density":
        if len(args) == 1:
            if state["density"] is not None:
                print("Override density: {}".format(state["density"]))
            print("Physical density: 420")
        elif args[1] == "reset":
            state["density"] = None
            save()
        else:
            state["density"] = args[1]
            save()
    sys.exit(0)

if name == "getprop":
    print(state["timezone"])
    sys.exit(0)

if name == "ime":
    sys.exit(0)

print("unsupported fake command: {}".format(name))
sys.exit(1)
'''


def run(applier, args, env):
    result = subprocess.run(
        ([sys.executable, str(applier)] if str(applier).endswith(".py") else [str(applier)]) + args,
        capture_output=True,
        text=True,
        env=env,
    )
    return result.returncode, result.stdout + result.stderr


def main():
    applier = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        fake_bin = root / "bin"
        fake_bin.mkdir()
        fake = fake_bin / "android-command"
        fake.write_text(FAKE.replace("#!/usr/bin/env python3", f"#!{sys.executable}", 1))
        fake.chmod(0o755)
        for command in ("dumpsys", "pm", "settings", "cmd", "appops", "wm", "getprop", "ime"):
            os.symlink(fake, fake_bin / command)

        state_file = root / "fake-state.json"
        state_dir = root / "state"
        env = dict(os.environ)
        env["PATH"] = f"{fake_bin}:{Path(sys.executable).parent}:/usr/bin:/bin"
        env["FAKE_STATE"] = str(state_file)

        profile = root / "profile.json"
        profile.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "android": {
                        "user": 0,
                        "apps": {"com.example": {"permissions": {"camera": True}}},
                        "settings": {
                            "display": {"darkMode": True},
                            "raw": {"system": {"screen_off_timeout": 60000}},
                        },
                    },
                }
            )
        )

        code, output = run(
            applier,
            ["plan", "--profile", str(profile), "--state", str(state_dir)],
            env,
        )
        assert code == 0, output
        assert "Android changes:" in output, output
        assert not state_file.exists() or json.loads(state_file.read_text())["granted"] is False

        code, output = run(
            applier,
            ["apply", "--profile", str(profile), "--state", str(state_dir)],
            env,
        )
        assert code == 0, output
        state = json.loads(state_file.read_text())
        assert state["granted"] is True, state
        assert state["night"] == "yes", state
        assert state["settings"]["system/screen_off_timeout"] == "60000", state

        journal = json.loads((state_dir / "journal.json").read_text())
        assert journal["apps"]["com.example"]["perm:android.permission.CAMERA"] == "0,1,0", journal
        assert journal["system"]["darkMode"] == "no", journal
        assert journal["system"]["raw:system:screen_off_timeout"] is None, journal

        code, output = run(
            applier,
            ["apply", "--profile", str(profile), "--state", str(state_dir)],
            env,
        )
        assert code == 0, output
        assert "nothing to change" in output, output

        empty = root / "empty.json"
        empty.write_text(json.dumps({"schemaVersion": 1, "android": {"user": 0}}))
        code, output = run(
            applier,
            ["apply", "--profile", str(empty), "--state", str(state_dir)],
            env,
        )
        assert code == 0, output
        state = json.loads(state_file.read_text())
        assert state["granted"] is False, state
        assert state["night"] == "no", state
        assert "system/screen_off_timeout" not in state["settings"], state

        journal = json.loads((state_dir / "journal.json").read_text())
        assert journal == {"apps": {}, "system": {}}, journal

    print("android apply tests passed")


if __name__ == "__main__":
    main()
