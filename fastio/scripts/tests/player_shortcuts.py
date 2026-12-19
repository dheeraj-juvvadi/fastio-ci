"""Exercise the production OSC shortcut map on owned local video, with no window or network."""
import json
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

SCRIPT = Path(__file__).resolve().parents[1] / "fastio_osc.lua"
DEFAULT = dict(pause="SPACE", seekBack="LEFT", seekForward="RIGHT", volumeUp="UP", volumeDown="DOWN",
               mute="m", captions="c", fullscreen="f", frameBack=",", frameForward=".", normalSpeed="")


def main():
    if sys.argv[1:] == ["--swift-maps"]:
        maps = json.load(sys.stdin)
    else:
        def payload(choices):
            return "\n".join(key + "=" + value for key, value in choices.items())
        maps = [payload(dict(DEFAULT, seekForward="h|Ctrl+J")), payload(DEFAULT)]

    with tempfile.TemporaryDirectory(prefix="fastio-shortcut-", dir="/tmp") as temp:
        root = Path(temp)
        env = {"HOME": temp, "TMPDIR": temp, "PATH": "/opt/homebrew/bin:/usr/bin:/bin", "LC_ALL": "C"}
        movie, ipc = root / "fixture.mkv", root / "mpv.sock"
        subprocess.run([shutil.which("ffmpeg", path=env["PATH"]), "-v", "error", "-nostdin", "-f", "lavfi",
                        "-i", "color=size=160x90:rate=12:duration=40", "-c:v", "libx264", "-preset", "ultrafast",
                        "-g", "12", str(movie)], env=env, check=True)
        process = subprocess.Popen([shutil.which("mpv", path=env["PATH"]), "--no-config", "--vo=null", "--ao=null",
                                    "--pause", "--start=10", "--idle", "--no-terminal", "--load-scripts=no",
                                    "--input-ipc-server=" + str(ipc), "--script=" + str(SCRIPT), str(movie)], env=env,
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            with socket.socket(socket.AF_UNIX) as client:
                client.settimeout(4)
                deadline = time.monotonic() + 5
                while True:
                    try:
                        client.connect(str(ipc))
                        break
                    except (FileNotFoundError, ConnectionRefusedError):
                        if time.monotonic() >= deadline:
                            raise
                        time.sleep(.025)
                with client.makefile("rwb", buffering=0) as stream:
                    serial = 0

                    def command(*args):
                        nonlocal serial
                        serial += 1
                        stream.write((json.dumps({"command": list(args), "request_id": serial}) + "\n").encode())
                        while True:
                            line = stream.readline()
                            if not line:
                                raise RuntimeError("Fixture mpv closed the IPC connection")
                            result = json.loads(line)
                            if result.get("request_id") == serial:
                                return result

                    def at(expected):
                        until = time.monotonic() + 4
                        while time.monotonic() < until:
                            pos = command("get_property", "time-pos").get("data")
                            if pos is not None and abs(pos - expected) < .12:
                                return pos
                            time.sleep(.04)
                        raise AssertionError(f"expected {expected}s, observed {pos}")

                    def set_map(payload):
                        assert command("set_property", "user-data/fastio-shortcuts", payload)["error"] == "success"
                        time.sleep(.15)

                    at(10)
                    set_map(maps[0])
                    command("keypress", "RIGHT")
                    time.sleep(.65)
                    at(10)
                    command("keypress", "h")
                    at(15)
                    command("keypress", "Ctrl+J")
                    at(20)
                    set_map(maps[1])
                    command("keypress", "h")
                    time.sleep(.55)
                    at(20)
                    command("keypress", "RIGHT")
                    at(25)
                    assert command("get_property", "pause")["data"] is True
                    print("Old RIGHT stayed at 10 s, h advanced to 15 s, Ctrl+J to 20 s, restored RIGHT to 25 s.")
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    main()
