#!/usr/bin/env python3
"""Decode two local MKVs through Fastio's bundled libmpv and nvp. Requires macOS, ffmpeg and clang.

    python3 player/tests/decoded_movie_reliability.py --app PATH/fastio.app --output NEW_DIRECTORY

Supply --helper to test a candidate against the same viewer, or --hevc and --high-rate
to reuse already generated 144 s HEVC/240 s H.264 fixtures. Both inputs use 24 fps.
"""

import argparse
import contextlib
import hashlib
import http.server
import importlib.util
import json
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlsplit

from loopback_helper import helper_command

ROOT = Path(__file__).resolve().parents[2]
HOST = "fixture.apac.tb-cdn.pw"
DURATIONS = {"hevc": 144, "high": 240}
FRAME = re.compile(r"pts_time:([\d.]+).*? checksum:([0-9A-F]{8})")


def ffmpeg(*args):
    return subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-threads", "1",
                           "-filter_threads", "1", *map(str, args)], capture_output=True, check=True)


def fixtures(args, work):
    hevc = args.hevc or work / "hevc.mkv"
    if args.hevc is None:
        segment = work / "segment.mkv"
        ffmpeg("-f", "lavfi", "-i", "testsrc2=size=480x270:rate=24:duration=18",
               "-vf", "scale=1920:1080:flags=fast_bilinear", "-an", "-c:v", "hevc_videotoolbox",
               "-b:v", "6M", "-g", "48", segment)
        parts = work / "parts.txt"
        parts.write_text("file 'segment.mkv'\n" * 8)
        ffmpeg("-f", "concat", "-i", parts, "-c", "copy", hevc)
    high = args.high_rate or work / "high.mkv"
    if args.high_rate is None:
        # Filler makes near-EOF a genuine large byte range while keeping CPU use low.
        ffmpeg("-f", "lavfi", "-i", "testsrc2=size=192x108:rate=24:duration=240",
               "-an", "-c:v", "libx264", "-threads", "1", "-preset", "ultrafast",
               "-g", "24", "-keyint_min", "24", "-sc_threshold", "0", "-b:v", "20M",
               "-minrate", "20M", "-maxrate", "20M", "-bufsize", "2M",
               "-x264-params", "nal-hrd=cbr", high)
    return {"hevc": hevc, "high": high}


class MovieServer(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, media):
        super().__init__(("127.0.0.1", 0), RangeHandler)
        self.media = media
        self.lock = threading.Lock()
        self.requests = 0
        self.interrupt_high = True
        self.interrupted = None

    def handle_error(self, request, client_address):
        # Replacing a seek normally closes its keep-alive socket.
        if not isinstance(sys.exc_info()[1], (ConnectionResetError, BrokenPipeError)):
            super().handle_error(request, client_address)


class RangeHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.respond(True)

    def do_HEAD(self):
        self.respond(False)

    def respond(self, send_body):
        name = Path(urlsplit(self.path).path).stem
        if name not in self.server.media:
            self.send_error(404)
            return
        file = self.server.media[name]
        size = file.stat().st_size
        span = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        start = int(span[1]) if span else 0
        end = min(int(span[2]), size - 1) if span and span[2] else size - 1
        if start > end:
            self.send_response(416)
            self.send_header("Content-Range", f"bytes */{size}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        with self.server.lock:
            sequence = self.server.requests
            self.server.requests += int(send_body)
            interrupt = send_body and name == "high" and self.server.interrupt_high and end - start >= 196608
            if interrupt:
                self.server.interrupt_high = False
        time.sleep((.08, .22, .13, .25)[sequence % 4])
        self.send_response(206 if span else 200)
        self.send_header("Content-Type", "video/x-matroska")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        if span:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if not send_body:
            return
        sent = 0
        try:
            with file.open("rb") as source:
                source.seek(start)
                while sent <= end - start:
                    block = source.read(min(65536, end - start + 1 - sent))
                    self.wfile.write(block)
                    sent += len(block)
                    if interrupt and sent >= 131072:
                        self.server.interrupted = {"start": start, "end": end, "sent": sent}
                        self.close_connection = True
                        self.connection.shutdown(socket.SHUT_RDWR)
                        return
                    time.sleep((.008, .013, .010, .019)[(sent // 65536) % 4])
        except (ConnectionResetError, BrokenPipeError):
            pass


@contextlib.contextmanager
def daemon(helper, work, output):
    ctl = work / "control"
    slots = work / "slots"
    slots.mkdir(mode=0o700)
    env = {"HOME": str(work), "TMPDIR": str(work), "PATH": "/usr/bin:/bin", "NVP_DIAG": "0",
           "NVP_MPV": "/usr/bin/true", "NVP_CACHE_DIR": str(work / "cache"), "NVP_TRANSFER_SLOT_DIR": str(slots)}
    with (output / "nvp.log").open("w") as log:
        process = subprocess.Popen(helper_command(work, HOST, helper, ctl), env=env, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 12
            while not ctl.is_socket():
                if process.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("No loopback helper socket. See nvp.log")
                time.sleep(.025)
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(10)
                sock.connect(str(ctl))
                with sock.makefile("rb") as replies:
                    def call(op, **arguments):
                        sock.sendall(json.dumps(dict(op=op, **arguments)).encode() + b"\n")
                        for line in replies:
                            reply = json.loads(line)
                            if "ok" in reply:
                                if not reply["ok"]:
                                    raise RuntimeError((op, reply))
                                return reply
                        raise EOFError("Helper disconnected")
                    call("embedded", on=True)
                    yield call
        finally:
            process.terminate()
            try:
                process.wait(5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def decoder(app, output):
    path = ROOT / "design/v3/handoff/packaged-playback-evidence/probe-hevc.py"
    spec = importlib.util.spec_from_file_location("packaged_decoder", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.MPV(app, output)


def reference(file, seconds):
    result = ffmpeg("-ss", seconds, "-i", file, "-frames:v", "1", "-vf", "showinfo", "-an", "-f", "null", "-")
    return re.search(r"\bchecksum:([0-9A-F]{8})", result.stderr.decode())[1]


def run(args, results):
    output = args.output
    with tempfile.TemporaryDirectory(prefix="nvp-movie-", dir="/tmp") as scratch, contextlib.ExitStack() as stack:
        work = Path(scratch)
        media = fixtures(args, work)
        server = MovieServer(media)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.server_close)
        stack.callback(server.shutdown)
        call = stack.enter_context(daemon(args.helper, work, output))
        player = decoder(args.app, output)
        stack.callback(player.close)
        def play(name, start):
            key = hashlib.sha1(name.encode()).hexdigest() + "/-/-"
            call("open", key=key, url=f"http://{HOST}:{server.server_port}/{name}.mkv", start=start,
                 size_bytes=media[name].stat().st_size, duration_s=DURATIONS[name])
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline:
                proxy = call("proxy").get("url")
                if proxy:
                    if urlsplit(proxy).hostname != "127.0.0.1":
                        raise RuntimeError("Proxy must be local")
                    player.command("loadfile", proxy, "replace", -1, {"start": start})
                    return
                time.sleep(.025)
            raise RuntimeError("No loopback playback URL")

        def verify(name, seconds, operation):
            get_count = server.requests
            begin = time.monotonic()
            if operation == "seek":
                player.command("seek", seconds, "absolute+exact")
            else:
                play(name, seconds)
            frame = player.frame(seconds, timeout=75)
            elapsed = round((time.monotonic() - begin) * 1000)
            if abs(frame["time_pos"] - seconds) > .25:
                raise AssertionError(("wrong playhead", seconds, frame))
            call("mpv_state", line=f"position={frame['time_pos']} duration={DURATIONS[name]} paused=0 buffering=0 frame=1")
            player.command("set", "pause", False)
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                position = player.get("time-pos") or 0
                if seconds + 1 <= position < seconds + 3:
                    break
                time.sleep(.025)
            else:
                raise AssertionError(("clock did not advance", name, seconds))
            player.command("set", "pause", True)
            result = {"media": name, "operation": operation, "target": seconds,
                      "first_frame_ms": elapsed, "advanced_to": round(position, 3),
                      "advance_ms": round((time.monotonic() - begin) * 1000) - elapsed,
                      "origin_gets": server.requests - get_count}
            print(json.dumps(result), flush=True)
            results["checks"].append(result)

        for name, start, seeks in (("hevc", 0, (79, 13, 116)), ("high", 61.25, (167, 29, 198, 87))):
            verify(name, start, "open")
            for target in seeks:
                verify(name, target, "seek")
            player.command("stop")
        verify("high", 31, "reopen")
        verify("high", 229, "seek")
        # Wait for the old title to own a real proxy read before cancelling it.
        # The origin's response delay leaves time to act without guessing.
        helper_log = output / "nvp.log"
        cancel_offset = helper_log.stat().st_size
        player.command("seek", 147, "absolute+exact")
        cancel_deadline = time.monotonic() + 5
        while time.monotonic() < cancel_deadline:
            with helper_log.open("rb") as trace:
                trace.seek(cancel_offset)
                pending = trace.read().decode(errors="replace")
            if re.search(r"client-req .*action=Seek pos_s=147(?:\.|\s)", pending):
                break
            time.sleep(.005)
        else:
            raise AssertionError("Cancelled seek did not reach the proxy")
        results["cancelled_seek_pending"] = player.get("seeking") is True
        if not results["cancelled_seek_pending"]:
            raise AssertionError("Fixture missed the in-flight seek before cancellation")
        player.command("stop")
        verify("hevc", 37.25, "next-file-after-cancel")
        results["interrupted_response"] = server.interrupted
        if not server.interrupted:
            raise AssertionError("No origin response was interrupted")

        # Compare the actual decoded pixels at both timestamps to direct-file decode.
        player.command("stop")
        frames = {(round(float(t), 3), checksum) for t, checksum in
                  FRAME.findall((output / "libmpv.log").read_text(errors="replace"))}
        for check in results["checks"]:
            checksums = []
            for seconds in (check["target"], check["target"] + 1):
                expected = reference(media[check["media"]], seconds)
                if (seconds, expected) not in frames:
                    raise AssertionError(("decoded pixels differ from local file", check["media"], seconds))
                checksums.append(expected)
            check["reference_checksums"] = checksums
        # Tiny true EOF reads must retain the metadata lane. A film frame in
        # the final 32 MiB needs the seek lane even though its range ends at EOF.
        trace = helper_log.read_text(errors="replace")
        last_byte = media["high"].stat().st_size - 1
        requests = re.findall(
            r"client-req gen=(\d+) GET (\d+)-(\d+) len=(\d+) action=(\w+) pos_s=([\d.]+)", trace)
        footer = [int(length) for _, _, end, length, action, _ in requests
                  if int(end) == last_byte and int(length) < 65536 and action == "Tail"]
        final_media = [int(length) for _, _, end, length, action, pos in requests
                       if int(end) == last_byte and abs(float(pos) - 229) < 1
                       and 65536 < int(length) < 32 * 1024**2 and action == "Seek"]
        results.update(footer_bytes=footer, final_media_range_bytes=final_media)
        if not footer or not final_media:
            raise AssertionError("True footer and late media did not take their respective request lanes")
        late = next(row for row in results["checks"] if row["target"] == 229)
        if late["first_frame_ms"] > args.late_limit * 1000:
            raise AssertionError(f"Final-32MiB media seek took {late['first_frame_ms']} ms (limit {args.late_limit:g}s)")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--helper", type=Path)
    parser.add_argument("--output", type=Path, required=True, help="new folder for logs and result.json")
    parser.add_argument("--hevc", type=Path, help="reuse the 144 s 1080p HEVC fixture")
    parser.add_argument("--high-rate", type=Path, help="reuse the 240 s 20 Mb/s H.264 MKV")
    parser.add_argument("--late-limit", type=float, default=10, help="maximum seconds to decode the final jump")
    args = parser.parse_args()
    args.app = args.app.resolve()
    args.helper = (args.helper or args.app / "Contents/Helpers/nvp").resolve()
    args.output.mkdir(parents=True, exist_ok=False)
    results = {"checks": [], "helper_sha256": hashlib.sha256(args.helper.read_bytes()).hexdigest(),
               "libmpv_sha256": hashlib.sha256((args.app / "Contents/Frameworks/libmpv.2.dylib").read_bytes()).hexdigest()}
    try:
        run(args, results)
        results["passed"] = True
    except Exception as error:
        results.update(passed=False, error=str(error))
        raise
    finally:
        (args.output / "result.json").write_text(json.dumps(results, indent=2) + "\n")


if __name__ == "__main__":
    main()
