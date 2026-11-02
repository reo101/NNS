import os
import signal
import socket
import sys
import time

if os.environ.get("OKC_TEST_MODE") == "exit":
    sys.exit(9)
if os.environ.get("OKC_TEST_MODE") == "never":
    time.sleep(30)
else:
    endpoint = socket.socket(socket.AF_UNIX)
    endpoint.bind(sys.argv[sys.argv.index("--addr") + 1])
    endpoint.listen()
    while True:
        time.sleep(1)
