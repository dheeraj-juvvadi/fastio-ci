"""Exercise production OSC shortcuts and the timeline on local video without a window or network."""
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


# vo=null has no window geometry or observable bitmap plane. Supply only
# those inputs/sinks. The production OSC, timers, IPC and seeks run in mpv.
HEADLESS_OSC = r"""
local mp = require 'mp'
local get, observe, command, create = mp.get_property_native, mp.observe_property, mp.commandv, mp.create_osd_overlay
local values, callbacks = {['osd-dimensions'] = {w = 1440, h = 900}}, {}
local path, adds, seeks, dock = '', 0, 0, nil
local function virtual(name) return name == 'mouse-pos' or name == 'osd-dimensions' end
function mp.get_property_native(name, ...)
    if virtual(name) then return values[name] end
    return get(name, ...)
end
function mp.observe_property(name, kind, callback)
    if virtual(name) then callbacks[name] = callback; return end
    return observe(name, kind, callback)
end
function mp.create_osd_overlay(...)
    local osd = create(...)
    dock = dock or osd
    return osd
end
function mp.commandv(name, ...)
    local id, x, y, file = ...
    if name == 'overlay-add' and id == 8 then path, adds = file, adds + 1; return true end
    if name == 'overlay-remove' and id == 8 then path = ''; return true end
    if name == 'seek' then seeks = seeks + 1 end
    return command(name, ...)
end
mp.register_script_message('fixture-input', function(name, a, b)
    a, b = tonumber(a), tonumber(b)
    values[name] = name == 'mouse-pos' and {x = a, y = b} or {w = a, h = b}
    callbacks[name](name, values[name])
end)
mp.register_script_message('fixture-report', function(token)
    local data = dock.data or ''
    mp.set_property_native('user-data/fastio-test-report', {
        token = token, path = path, adds = adds, seeks = seeks,
        request = get('user-data/fastio-scene-preview', ''),
        chapter = data:find('Crossing', 1, true) and 'Crossing' or data:find('Approach', 1, true) and 'Approach' or '',
    })
end)
dofile(os.getenv('FASTIO_TEST_OSC'))
"""
CHAPTERS = b""";FFMETADATA1
[CHAPTER]
TIMEBASE=1/1000
START=0
END=20000
title=Approach
[CHAPTER]
TIMEBASE=1/1000
START=20000
END=40000
title=Crossing
"""


def check_timeline(command, at, root):
    def send(*args):
        result = command(*args)
        assert result["error"] == "success", (args, result)

    def message(*args):
        send("script-message", *map(str, args))

    def move(x):
        message("fixture-input", "mouse-pos", x, 788)

    def report():
        token = str(time.monotonic_ns())
        message("fixture-report", token)
        until = time.monotonic() + 2
        while time.monotonic() < until:
            item = command("get_property", "user-data/fastio-test-report").get("data")
            if item and item["token"] == token:
                item["request"] = (item.get("request") or "").strip('"')
                return item
            time.sleep(.005)
        raise AssertionError("OSC did not report pointer state")

    def sample(x, time_ms, held_path=""):
        move(x)
        until = time.monotonic() + 2
        while time.monotonic() < until:
            item = report()
            # The first hover is empty. Later misses keep the last valid
            # bitmap while the marker and chapter follow the new pointer.
            assert item["path"] == held_path, ("unexpected image during cue miss", held_path, item)
            fields = item["request"].split("|")
            if len(fields) == 4 and round(float(fields[1]) * 1000) == time_ms:
                return fields, item
            time.sleep(.01)
        raise AssertionError(f"no request at {time_ms} ms, observed {item}")

    def reply(fields, label, first, limit, sampled=None):
        seq, _, width, height = fields
        path = root / (label + ".still.bgra")
        path.write_bytes(bytes(int(width) * int(height) * 4))
        lines = [seq, str(path), str(first), str(limit)]
        if sampled:
            lines.append(sampled[0])
        message("fastio-scene-stored" if sampled else "fastio-scene-preview", "\n".join(lines))
        return str(path)

    before = report()["seeks"]
    start, probe = sample(32, 0)
    assert probe["chapter"] == "Approach"
    opening = reply(start, "opening", 0, 1)
    assert report()["path"] == opening
    for x in range(33, 65):
        move(x)
    held = report()
    assert held["path"] == opening and held["request"].split("|")[0] == start[0]
    prior, probe = sample(548, 15000, opening)
    assert probe["chapter"] == "Approach"
    cut, probe = sample(720, 20000, opening)
    assert probe["chapter"] == "Crossing"
    last, probe = sample(1408, 39999, opening)
    adds = probe["adds"]
    middle = reply(last, "middle", 20, 21, sampled=cut)
    left = reply(prior, "left", 15, 20)
    late = report()
    assert late["path"] == opening and late["adds"] == adds, ("out-of-order replies changed the held image", late)
    ending = reply(last, "ending", 39, 40)
    assert report()["path"] == ending
    for x, expected, chapter in [(720, middle, "Crossing"), (719, left, "Approach"),
                                 (720, middle, "Crossing"), (32, opening, "Approach")]:
        move(x)
        item = report()
        assert (item["path"], item["chapter"]) == (expected, chapter), item
    message("fastio-pointer-left")
    assert not report()["path"]
    message("fastio-pointer-entered")
    assert report()["path"] == opening
    message("fixture-input", "osd-dimensions", 1442, 900)
    resized = report()
    assert not resized["path"] and not resized["request"] and resized["seeks"] == before
    at(25)

    message("fixture-input", "osd-dimensions", 1440, 900)
    move(376)
    send("keydown", "MBTN_LEFT")
    move(1064)
    time.sleep(.4)
    assert report()["seeks"] == before
    at(25)
    send("keyup", "MBTN_LEFT")
    at(30)
    done = report()
    assert done["seeks"] == before + 1 and not done["path"] and not done["request"]
    assert command("get_property", "pause")["data"] is True
    print("Exact chapter cuts, reverse hover, late replies, leave and resize kept 25 s. Release sought once to 30 s.")


def main():
    if sys.argv[1:] == ["--swift-maps"]:
        maps = json.load(sys.stdin)
    else:
        def payload(choices):
            return "\n".join(key + "=" + value for key, value in choices.items())
        maps = [payload(dict(DEFAULT, seekForward="h|Ctrl+J")), payload(DEFAULT)]

    path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    ffmpeg, mpv = shutil.which("ffmpeg", path=path), shutil.which("mpv", path=path)
    if not mpv or not ffmpeg:
        missing = [name for name, tool in (("mpv", mpv), ("ffmpeg", ffmpeg)) if not tool]
        raise SystemExit("Missing local executable for the headless OSC fixture: " + ", ".join(missing))
    with tempfile.TemporaryDirectory(prefix="fastio-shortcut-", dir="/tmp") as temp:
        root = Path(temp)
        env = {"HOME": temp, "TMPDIR": temp, "PATH": path, "LC_ALL": "C", "FASTIO_TEST_OSC": str(SCRIPT)}
        movie, ipc, fixture = root / "fixture.mkv", root / "mpv.sock", root / "fixture.lua"
        fixture.write_text(HEADLESS_OSC, encoding="utf-8")
        subprocess.run([ffmpeg, "-v", "error", "-nostdin", "-f", "lavfi",
                        "-i", "color=size=160x90:rate=12:duration=40", "-f", "ffmetadata", "-i", "pipe:0",
                        "-map_chapters", "1", "-c:v", "libx264", "-preset", "ultrafast", "-g", "12", str(movie)],
                       input=CHAPTERS, env=env, check=True)
        process = subprocess.Popen([mpv, "--no-config", "--vo=null", "--ao=null",
                                    "--pause", "--start=10", "--idle", "--no-terminal", "--osc=no", "--load-scripts=no",
                                    "--input-ipc-server=" + str(ipc), "--script=" + str(fixture), str(movie)], env=env,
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
                                if not command("get_property", "seeking").get("data"):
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
                    check_timeline(command, at, root)
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    main()
