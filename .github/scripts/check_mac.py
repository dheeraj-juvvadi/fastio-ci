"""Stream each Mac test partition. On a stall, report the test process's own stack."""
from pathlib import Path
import os
import selectors
import signal
import subprocess
import sys
import time

QUIET_LIMIT = 180


def test_processes(owner):
    # SwiftPM creates a separate process group for xctest. Follow only the
    # descendants of the process we launched, even across group changes.
    rows = subprocess.check_output(["ps", "-axo", "pid=,ppid=,comm="], text=True)
    parents, programs = {}, {}
    for line in rows.splitlines():
        fields = line.split(None, 2)
        if len(fields) == 3 and fields[0].isdigit() and fields[1].isdigit():
            pid = int(fields[0])
            parents[pid] = int(fields[1])
            programs[pid] = Path(fields[2]).name
    for pid, program in programs.items():
        if program not in ("xctest", "fastioPackageTests", "swift-testing-helper"):
            continue
        parent = pid
        seen = set()
        while parent in parents and parent not in seen:
            seen.add(parent)
            parent = parents[parent]
            if parent == owner:
                yield pid
                break


def sample_tests(owner, temporary, *, guide=False):
    """Only inspect the runner's own test executable. Do not emit an environment dump."""
    for pid in test_processes(owner):
        trace = temporary / ("sample-" + str(pid) + ".txt")
        try:
            subprocess.run(["/usr/bin/sample", str(pid), "5" if guide else "1",
                            "2" if guide else "10", "-file", str(trace)],
                           check=True, timeout=12, capture_output=True)
            lines = trace.read_text(errors="replace").partition("Call graph:")[2].splitlines()
            # Include the first layout and the post-parse layout. A sample
            # started at selection missed the first turn in the replay.
            for entry in lines[:650 if guide else 135]:
                print(entry[:320])
        except (OSError, subprocess.SubprocessError):
            print("Could not sample the stalled test process.")
        finally:
            trace.unlink(missing_ok=True)


def run(suite, args):
    temporary = Path(os.environ["RUNNER_TEMP"])
    profile = suite == "guide-profile"
    recent = b""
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
                    if profile:
                        # The original measurements have already failed and
                        # retain their outcome. Only sample the isolated replay.
                        recent = (recent + chunk)[-16384:]
                        if b"PANEL LiveTV inactive CPU=" in recent:
                            print("Diagnostic replay of Live TV reopen and source selection", flush=True)
                            sample_tests(child.pid, temporary, guide=True)
                            profile = False
                    last = time.monotonic()
                else:
                    print("::error::No test output for three minutes in " + suite, flush=True)
                    sample_tests(child.pid, temporary)
                    for pid in test_processes(child.pid):
                        try:
                            os.kill(pid, signal.SIGTERM)
                        except ProcessLookupError:
                            pass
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
