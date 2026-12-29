#!/usr/bin/env python3
"""Measure decoded playback under a per-connection bottleneck using only loopback media."""
import argparse
import contextlib
import hashlib
import http.server
import json
import pathlib
import re
import tempfile
import threading
import time
from urllib.parse import urlsplit

from decoded_movie_reliability import HOST, daemon, decoder, ffmpeg

DURATION = 90
CHUNK = 128 * 1024


class Origin(http.server.ThreadingHTTPServer):
    daemon_threads = True
    def __init__(self, media, mbps):
        super().__init__(("127.0.0.1", 0), Handler)
        self.media = media
        self.bytes_per_second = mbps * 1_000_000 / 8
        self.active = self.peak = self.bytes = self.requests = 0
        self.lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header("Content-Length", self.server.media.stat().st_size)
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()

    def do_GET(self):
        origin = self.server
        total = origin.media.stat().st_size
        match = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        start = int(match[1]) if match else 0
        end = min(total - 1, int(match[2])) if match and match[2] else total - 1
        if not 0 <= start <= end < total:
            self.send_response(416)
            self.send_header("Content-Range", f"bytes */{total}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        with origin.lock:
            origin.requests += 1
            origin.active += 1
            origin.peak = max(origin.active, origin.peak)
        try:
            time.sleep(.08)
            self.send_response(206 if match else 200)
            if match:
                self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            self.send_header("Content-Length", end - start + 1)
            self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
            began = time.monotonic()
            sent = 0
            with origin.media.open("rb") as media:
                media.seek(start)
                while sent < end - start + 1:
                    data = media.read(min(CHUNK, end - start + 1 - sent))
                    if not data:
                        return
                    sent += len(data)
                    time.sleep(max(0, began + sent / origin.bytes_per_second - time.monotonic()))
                    self.wfile.write(data)
                    with origin.lock:
                        origin.bytes += len(data)
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            with origin.lock:
                origin.active -= 1


def run(args):
    args.output.mkdir(parents=True, exist_ok=False)
    if not args.media.exists():
        ffmpeg("-f", "lavfi", "-i", f"testsrc2=size=256x144:rate=24:duration={DURATION}",
               "-an", "-c:v", "libx264", "-threads", "1", "-preset", "ultrafast",
               "-g", "24", "-keyint_min", "24", "-sc_threshold", "0", "-b:v", "85M",
               "-minrate", "85M", "-maxrate", "85M", "-bufsize", "8.5M",
               "-x264-params", "nal-hrd=cbr", args.media)
    app = args.app.resolve()
    helper = (args.helper or app / "Contents/Helpers/nvp").resolve()
    origin = Origin(args.media, args.mbps)
    threading.Thread(target=origin.serve_forever, daemon=True).start()
    started = time.monotonic()
    samples = []
    try:
        with tempfile.TemporaryDirectory(prefix="fastio-reserve-") as tmp, daemon(helper, pathlib.Path(tmp), args.output) as call, contextlib.closing(decoder(app, args.output)) as mpv:
            key = hashlib.sha1(b"per-connection-reserve").hexdigest() + "/-/-"
            call("open", key=key, url=f"http://{HOST}:{origin.server_port}/fixture.mkv",
                 size_bytes=args.media.stat().st_size, start=8, duration_s=DURATION)
            while not (proxy := call("proxy").get("url")):
                if time.monotonic() - started > 15:
                    raise RuntimeError("proxy startup timeout")
                time.sleep(.03)
            assert urlsplit(proxy).hostname == "127.0.0.1"
            for name, value in [("cache", "yes"), ("demuxer-max-bytes", "150MiB"),
                                ("cache-pause-initial", "no"), ("cache-pause-wait", "1"),
                                ("pause", "no")]:
                mpv.command("set", name, value)
            mpv.command("loadfile", proxy, "replace", -1, {"start": 8})
            first_frame = None
            last_report = 0
            while not first_frame or time.monotonic() - first_frame < args.seconds:
                now = time.monotonic()
                pos = mpv.get("time-pos")
                seek = mpv.get("seeking") is True
                buffered = mpv.get("demuxer-cache-duration")
                waiting = mpv.get("paused-for-cache") is True
                if not first_frame and isinstance(pos, (int, float)) and pos > 8.05 and not seek:
                    first_frame = now
                if not first_frame and now - started > 20:
                    raise RuntimeError("no advancing clock")
                if first_frame:
                    samples.append(dict(t=round(now-first_frame, 3), pos=pos, reserve=buffered, stalled=waiting))
                    if now - last_report >= 1:
                        line = f"position={pos} duration={DURATION} paused=0 buffering={int(waiting)} seeking={int(seek)} frame=1"
                        if buffered is not None and not seek:
                            line += f" buffer_ahead_s={buffered:.3f}"
                        call("mpv_state", key=key, line=line)
                        last_report = now
                time.sleep(.15)
            mpv.command("stop")
    finally:
        origin.shutdown()
        origin.server_close()
    stalled = sum(b["t"] - a["t"] for a, b in zip(samples, samples[1:]) if a["stalled"])
    result = dict(stalled_s=round(stalled, 3), advanced_s=round(samples[-1]["pos"]-samples[0]["pos"], 3),
                  final_reserve=samples[-1]["reserve"], peak_requests=origin.peak, requests=origin.requests,
                  fetched_bytes=origin.bytes, samples=samples)
    (args.output / "result.json").write_text(json.dumps(result, indent=2))
    print(json.dumps({k:v for k,v in result.items() if k != "samples"}), flush=True)
    if origin.peak > 4:
        raise RuntimeError("Media transfers exceeded the four-connection ceiling")
    if args.max_stall is not None:
        if stalled > args.max_stall or result["advanced_s"] < args.seconds - args.max_stall - 1:
            raise RuntimeError("Sustained decoded playback missed its reserve target")


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--app", type=pathlib.Path, required=True)
    p.add_argument("--helper", type=pathlib.Path)
    p.add_argument("--media", type=pathlib.Path, required=True, help="dedicated synthetic 85 Mb/s, 90 s MKV path")
    p.add_argument("--output", type=pathlib.Path, required=True, help="new directory")
    p.add_argument("--mbps", type=float, default=68, help="throughput per origin connection")
    p.add_argument("--seconds", type=int, default=35, choices=range(5, 76))
    p.add_argument("--max-stall", type=float, help="optional regression gate in seconds spent paused for cache")
    run(p.parse_args())
