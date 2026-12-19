"""Stream each Mac test partition. On a stall, report the test process's own stack."""
from pathlib import Path
import os
import selectors
import signal
import subprocess
import sys
import time

QUIET_LIMIT = 180


def sample_tests(owner, temporary):
    """Only inspect the runner's own test executable. Do not emit an environment dump."""
    for line in subprocess.check_output(["ps", "-axo", "pid,pgid,comm"], text=True).splitlines()[1:]:
        fields = line.split(None, 2)
        if len(fields) != 3 or fields[1] != str(owner):
            continue
        if Path(fields[2]).name not in ("xctest", "fastioPackageTests", "swift-testing-helper"):
            continue
        trace = temporary / ("sample-" + fields[0] + ".txt")
        try:
            subprocess.run(["/usr/bin/sample", fields[0], "1", "10", "-file", str(trace)],
                           check=True, timeout=12, capture_output=True)
            lines = trace.read_text(errors="replace").partition("Call graph:")[2].splitlines()
            for entry in lines[:100]:
                print(entry[:320])
        except (OSError, subprocess.SubprocessError):
            print("Could not sample the stalled test process.")
        finally:
            trace.unlink(missing_ok=True)


def run(suite, args):
    temporary = Path(os.environ["RUNNER_TEMP"])
    command = ["swift", "test", "--package-path", "fastio", "--skip-build", "-j", "3", *args]
    with (temporary / ("fastio-" + suite + ".log")).open("wb") as log, selectors.DefaultSelector() as ready:
        child = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 stdin=subprocess.DEVNULL, start_new_session=True)
        ready.register(child.stdout, selectors.EVENT_READ)
        last = time.monotonic()
        try:
            while True:
                if ready.select(max(0, last + QUIET_LIMIT - time.monotonic())):
                    chunk = os.read(child.stdout.fileno(), 65536)
                    if not chunk:
                        return child.wait(timeout=30)
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
                    log.write(chunk)
                    last = time.monotonic()
                else:
                    print("::error::No test output for three minutes in " + suite, flush=True)
                    sample_tests(child.pid, temporary)
                    return 124
        finally:
            if child.poll() is None:
                try:
                    os.killpg(child.pid, signal.SIGTERM)
                    child.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait()
                except ProcessLookupError:
                    pass


if __name__ == "__main__":
    raise SystemExit(run(sys.argv[1], sys.argv[2:]))
