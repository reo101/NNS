#!/usr/bin/env python3
"""Exercise the generated NoD profile steps with strict CLI and manifest stubs."""
import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def command(family, arguments):
    path = Path(os.environ["NNS_TEST_STATE"])
    state = json.loads(path.read_text())
    state["calls"].append([family, *arguments])
    path.write_text(json.dumps(state))
    profile = str(Path(os.environ["HOME"]) / ".nix-profile")
    if family == "nix":
        if len(arguments) < 2 or arguments[0] != "profile" or arguments[1] not in ("list", "remove", "add", "install"):
            sys.exit("profile flags must follow the subcommand")
        assert "--profile" in arguments, "Profile selection must be explicit"
        index = arguments.index("--profile")
        assert index >= 2 and arguments[index + 1] == profile, arguments
        action = arguments[1]
        if action == "list":
            if os.environ.get("NNS_TEST_LIST_FAIL"):
                sys.exit(17)
            if os.environ.get("NNS_TEST_BAD_JSON"):
                print("invalid JSON")
            else:
                print(json.dumps({"version": state["version"], "elements": state["elements"]}))
            return
        if action == "remove":
            assert arguments[index + 2] == "--", arguments
            selected = arguments[index + 3:]
            assert selected, "Empty remove operation"
            elements = state["elements"]
            if isinstance(elements, list):
                state["elements"] = [entry for number, entry in enumerate(elements) if str(number) not in selected]
            else:
                for name in selected:
                    del elements[name]
        else:
            state["installed"] = arguments[-1]
            elements = state["elements"]
            entry = {"storePaths": [arguments[-1]], "active": True}
            if isinstance(elements, list):
                elements.append(entry)
            else:
                elements["nix-on-droid-path"] = entry
    else:
        assert "--profile" in arguments, "Legacy profile selection must be explicit"
        index = arguments.index("--profile")
        assert arguments[index + 1] == profile
        assert not state["modern"], "nix-env must not inspect a modern profile"
        if "-q" in arguments:
            if state.get("home_manager", True):
                print("home-manager-path")
            return
        if "--set-flag" in arguments:
            state["priority"] = 120
        if "--install" in arguments:
            state["installed"] = arguments[-1]
    path.write_text(json.dumps(state))


def main():
    if sys.argv[1] in ("nix", "nix-env"):
        command(sys.argv[1], sys.argv[2:])
        return
    install, priority = map(Path, sys.argv[1:])
    old = {"storePaths": ["/nix/store/old-nix-on-droid-path"], "active": True}
    unrelated = {"storePaths": ["/nix/store/keep-package"], "active": True}
    prefix = {"storePaths": ["/nix/store/keep-nix-on-droid-path-extra"], "active": True}
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        home = root / "home with spaces"
        home.mkdir()
        profile = home / ".nix-profile"
        profile.mkdir()
        state_file = root / "state.json"
        environment = {**os.environ, "HOME": str(home), "NNS_TEST_STATE": str(state_file), "DRY_RUN_CMD": "", "VERBOSE_ARG": ""}

        def initialize(modern, elements=None, version=3, home_manager=True):
            (profile / "manifest.json").unlink(missing_ok=True)
            if modern:
                (profile / "manifest.json").write_text("{}")
            state = {"modern": modern, "version": version, "elements": copy.deepcopy(elements or {}), "calls": [], "home_manager": home_manager}
            state_file.write_text(json.dumps(state))
            return state

        def run(script, **changes):
            return subprocess.run([str(script)], env={**environment, **changes}, text=True, capture_output=True)

        def read():
            return json.loads(state_file.read_text())

        for version, elements in [(3, {"old-name": old, "keep": unrelated, "prefix": prefix}), (2, [old, unrelated, old, prefix])]:
            initialize(True, elements, version)
            result = run(priority)
            assert result.returncode == 0 and not read()["calls"], result.stderr
            result = run(install)
            assert result.returncode == 0, result.stderr
            state = read()
            assert state["installed"] == "/nix/var/nix/profiles/profile", state
            entries = state["elements"].values() if isinstance(state["elements"], dict) else state["elements"]
            assert unrelated in entries and prefix in entries and old not in entries, state
            assert sum(call[2] == "remove" for call in state["calls"]) == 1, state
            assert run(install).returncode == 0

        initialize(True, {"keep": unrelated})
        assert run(install).returncode == 0
        assert not any(call[2] == "remove" for call in read()["calls"])

        for failure in ("NNS_TEST_LIST_FAIL", "NNS_TEST_BAD_JSON"):
            initialize(True, {"old-name": old, "keep": unrelated})
            result = run(install, **{failure: "1"})
            assert result.returncode != 0, failure
            assert len(read()["calls"]) == 1 and "installed" not in read(), read()

        initialize(True, {"old-name": old, "keep": unrelated})
        before = copy.deepcopy(read()["elements"])
        result = run(install, DRY_RUN_CMD="echo")
        assert result.returncode == 0, result.stderr
        assert read()["elements"] == before and "installed" not in read()
        assert len(read()["calls"]) == 1

        initialize(False)
        assert run(priority).returncode == 0
        assert read()["priority"] == 120
        assert run(install).returncode == 0
        assert read()["installed"] == "/nix/var/nix/profiles/profile"
        assert all(call[0] == "nix-env" for call in read()["calls"])

        initialize(False, home_manager=False)
        assert run(priority).returncode == 0
        assert "priority" not in read()

        initialize(False)
        assert run(priority, DRY_RUN_CMD="echo").returncode == 0
        assert run(install, DRY_RUN_CMD="echo").returncode == 0
        assert "priority" not in read() and "installed" not in read()
    print("NoD modern/legacy profile selection, JSON parsing, failures and dry activation tests passed")


if __name__ == "__main__":
    main()
