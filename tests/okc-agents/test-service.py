"""Execute the generated wrapper. Only root/consumer IDs are mapped to the test UID."""
import os
from pathlib import Path
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time

source = Path(sys.argv[1]).read_text()
with tempfile.TemporaryDirectory() as directory:
    directory = Path(directory)
    home = directory / "home"
    home.mkdir(mode=0o700)
    wrapper = directory / "wrapper"
    # Nix builds run without root. Keep the real directory/socket operations,
    # but map the two configured owners to this test process's identity.
    source = source.replace("/nns-test/home", str(home))
    source = source.replace("12345:12345", f"{os.getuid()}:{os.getgid()}")
    source = source.replace('"$directory_fd")" = 0 ]', f'"$directory_fd")" = {os.getuid()} ]')
    wrapper.write_text(source)
    wrapper.chmod(0o755)
    socket_directory = home / ".okc"
    endpoint = socket_directory / "ssh-agent.sock"

    def execute(mode="socket"):
        return subprocess.Popen([str(wrapper)], env={**os.environ, "OKC_TEST_MODE": mode}, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    process = execute()
    try:
        deadline = time.monotonic() + 5
        while not endpoint.exists() or stat.S_IMODE(endpoint.stat().st_mode) != 0o666:
            assert process.poll() is None, process.communicate()
            assert time.monotonic() < deadline, "Socket did not appear"
            time.sleep(0.02)
        assert stat.S_IMODE(socket_directory.stat().st_mode) == 0o711
        assert stat.S_ISSOCK(endpoint.stat().st_mode)
        # Renaming the consumer-owned ancestor must not redirect cleanup.
        retired = home / ".okc-retired"
        socket_directory.rename(retired)
        socket_directory.mkdir(mode=0o711)
        replacement = socket_directory / "ssh-agent.sock"
        replacement.write_text("keep replacement")
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=5) == 0
        assert replacement.read_text() == "keep replacement"
        assert not (retired / "ssh-agent.sock").exists()
        replacement.unlink()
        socket_directory.rmdir()
        retired.rename(socket_directory)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()

    # Only other-identity write is refused. Group write belongs to the
    # consumer's own group, which the UID/GID check pins, and traversal is
    # required because Android app homes are commonly 0711 or 0771.
    home.chmod(0o707)
    process = execute()
    assert process.wait(timeout=5) != 0

    home.chmod(0o771)
    process = execute()
    try:
        deadline = time.monotonic() + 5
        while not endpoint.exists():
            assert process.poll() is None, process.communicate()
            assert time.monotonic() < deadline, "Socket did not appear"
            time.sleep(0.02)
    finally:
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=5) == 0
    home.chmod(0o700)

    # Refuse writable administrative contents before touching the socket.
    socket_directory.chmod(0o777)
    process = execute()
    assert process.wait(timeout=5) != 0
    socket_directory.chmod(0o711)

    # A symlink must not redirect privileged chmod or cleanup.
    protected = directory / "protected"
    protected.write_text("keep")
    protected.chmod(0o600)
    endpoint.symlink_to(protected)
    process = execute()
    assert process.wait(timeout=5) != 0
    assert protected.read_text() == "keep" and stat.S_IMODE(protected.stat().st_mode) == 0o600
    endpoint.unlink()

    endpoint.write_text("not a socket")
    process = execute()
    assert process.wait(timeout=5) != 0
    assert endpoint.read_text() == "not a socket"
    endpoint.unlink()

    stale = socket.socket(socket.AF_UNIX)
    stale.bind(str(endpoint))
    stale.close()
    if "real" in sys.argv[2:]:
        process = execute()
        try:
            time.sleep(0.5)
            assert process.poll() is None, process.communicate()
            assert stat.S_ISSOCK(endpoint.stat().st_mode)
            process.terminate()
            assert process.wait(timeout=5) == 0
            assert not endpoint.exists()
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
    else:
        process = execute("exit")
        assert process.wait(timeout=5) != 0
        assert not endpoint.exists()

        process = execute("never")
        assert process.wait(timeout=15) != 0
        assert not endpoint.exists()

    socket_directory.rmdir()
    socket_directory.symlink_to(directory)
    process = execute()
    assert process.wait(timeout=5) != 0
    print("Agent socket lifecycle, ownership-mode guards and path-safety tests passed")
