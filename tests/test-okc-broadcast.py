"""Exercise the consumer shim and the root broadcast helper.

Both scripts are run as the real files with fake `am` and `socat`
executables, so argument translation and rejection are checked without
Android or root privileges.
"""

import base64
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

helper = Path(sys.argv[1])
shim = Path(sys.argv[2])
GPG = "org.ddosolitary.okcagent/.GpgProxyReceiver"
SSH = "org.ddosolitary.okcagent/.SshProxyReceiver"


def encode(*fields):
    return " ".join(base64.b64encode(field.encode()).decode() for field in fields)


def line(kind, *fields):
    return " ".join([kind, encode(*fields)]).strip() + "\n"


def run(script, arguments, *, stdin, environment):
    return subprocess.run(
        ["bash", str(script), *arguments],
        input=stdin,
        text=True,
        capture_output=True,
        env={**os.environ, **environment},
    )


def main():
    with tempfile.TemporaryDirectory(prefix="okc-broadcast-") as directory:
        record = Path(directory) / "am-argv"
        am = Path(directory) / "am"
        am.write_text(
            "#!/bin/sh\n"
            f'printf "%s\\n" "$@" > {record}\n'
            'printf "Broadcast completed: result=0\\n"\n'
        )
        am.chmod(0o755)
        helper_environment = {"OKC_AM": str(am), "OKC_BASE64": "base64"}

        result = run(
            helper,
            [],
            stdin=line("gpg", "--ei", "proto", "2", "--ei", "port", "4444"),
            environment=helper_environment,
        )
        assert result.returncode == 0, result.stderr
        assert "Broadcast completed" in result.stdout, result.stdout
        recorded = record.read_text().splitlines()
        assert recorded == [
            "broadcast",
            "--user",
            "0",
            "-n",
            GPG,
            "--ei",
            "proto",
            "2",
            "--ei",
            "port",
            "4444",
        ], recorded

        result = run(
            helper,
            [],
            stdin=line("ssh", "--esa", "args", "YQ=="),
            environment=helper_environment,
        )
        assert result.returncode == 0, result.stderr
        assert record.read_text().splitlines() == [
            "broadcast",
            "--user",
            "0",
            "-n",
            SSH,
            "--esa",
            "args",
            "YQ==",
        ]

        record.unlink()
        for rejected in [
            line("root", "--ei", "proto", "2"),
            line("gpg", "--user", "0"),
            line("gpg", "--ei", "proto"),
            line("gpg", "positional"),
            "\n",
        ]:
            result = run(helper, [], stdin=rejected, environment=helper_environment)
            assert result.returncode != 0, (rejected, result.stdout)
            assert not record.exists(), rejected

        socket = str(Path(directory) / "broadcast.sock")
        captured = Path(directory) / "shim-payload"
        response = Path(directory) / "shim-response"
        socat = Path(directory) / "socat"
        socat.write_text(
            "#!/bin/sh\n"
            f'cat > {captured}\n'
            f'cat {response}\n'
        )
        socat.chmod(0o755)
        shim_environment = {
            "OKC_SOCAT": str(socat),
            "OKC_BASE64": "base64",
            "OKC_BROADCAST_SOCKET": socket,
        }
        response.write_text("Broadcast completed: result=0\n")

        result = run(
            shim,
            ["broadcast", "--user", "0", "-n", GPG, "--ei", "port", "4444"],
            stdin="",
            environment=shim_environment,
        )
        assert result.returncode == 0, result.stderr
        assert captured.read_text().strip() == "gpg " + encode("--ei", "port", "4444")

        for arguments in [
            ["broadcast", "--user", "0", "-n", "com.example/.Receiver"],
            ["start", "-n", GPG],
        ]:
            captured.unlink(missing_ok=True)
            result = run(shim, arguments, stdin="", environment=shim_environment)
            assert result.returncode != 0, arguments
            assert not captured.exists(), arguments

        response.write_text("okc-broadcast: rejected argument\n")
        result = run(
            shim,
            ["broadcast", "--user", "0", "-n", GPG, "--ei", "port", "4444"],
            stdin="",
            environment=shim_environment,
        )
        assert result.returncode != 0
        assert "rejected argument" in result.stderr, result.stderr

        # Exercise real socket half-close, not only argument translation.
        # The default 0.5-second drain loses a delayed Android reply.
        am.write_text(
            "#!/bin/sh\n"
            'printf "Broadcasting: Intent\n"\n'
            "sleep 1\n"
            'printf "Broadcast completed: result=0\n"\n'
        )
        listener = subprocess.Popen(
            [
                "socat", "-t", "10", f"UNIX-LISTEN:{socket},fork",
                f"EXEC:bash {helper}",
            ],
            env={**os.environ, **helper_environment},
            stderr=subprocess.PIPE,
        )
        try:
            deadline = time.monotonic() + 5
            while not Path(socket).exists():
                assert listener.poll() is None
                assert time.monotonic() < deadline
                time.sleep(0.02)
            result = run(
                shim,
                ["broadcast", "-n", GPG, "--ei", "port", "4444"],
                stdin="",
                environment={**shim_environment, "OKC_SOCAT": shutil.which("socat")},
            )
            assert result.returncode == 0, (result.stdout, result.stderr)
        finally:
            listener.terminate()
            listener.wait(timeout=5)

    print("Broadcast translation and delayed socket response tests passed")


main()
