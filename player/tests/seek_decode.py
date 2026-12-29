#!/usr/bin/env python3
"""Headless decoded-frame probe; no display, user config, or provider access.
Outer mode: seek_decode.py MEDIA MANIFEST LOG. Decoder mode is invoked by Rust.
Generate MEDIA with ffmpeg testsrc2, MPEG-2 TS, 360s, muxrate 4000000.
"""
import http.server
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time


def decode(url):
    with tempfile.TemporaryDirectory(prefix='nvp-mpv-seek-') as tmp:
        ipc = str(Path(tmp) / 'ipc')
        began = time.monotonic()
        p = subprocess.Popen(['/opt/homebrew/bin/mpv', '--no-config', '--vo=null', '--ao=null',
            '--hwdec=no', '--cache=no', '--pause', '--keep-open=yes', '--audio=no',
            '--input-ipc-server=' + ipc, url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + 20
            while not Path(ipc).exists():
                assert p.poll() is None and time.monotonic() < deadline
                time.sleep(.01)
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(20)
                sock.connect(ipc)
                reader = sock.makefile('rb')
                serial = 0
                def command(*args):
                    nonlocal serial
                    serial += 1
                    sock.sendall(json.dumps({'command': args, 'request_id': serial}).encode() + b'\n')
                    while True:
                        reply = json.loads(reader.readline())
                        if reply.get('request_id') == serial:
                            return reply.get('data')
                def frame(target):
                    deadline = time.monotonic() + 20
                    while time.monotonic() < deadline:
                        # MPEG-2 GOP timecode comes from decoded video-frame-info.
                        info = command('get_property', 'video-frame-info') or {}
                        stamp = info.get('gop-timecode')
                        parts = stamp.split(':') if stamp else []
                        pts = (int(parts[0])*3600 + int(parts[1])*60 + int(parts[2]) + int(parts[3])/24) if len(parts) == 4 else None
                        if pts is not None and abs(pts - target) <= 1.5:
                            return pts
                        time.sleep(.01)
                    raise RuntimeError(f'No decoded frame at {target}; last={info}')
                pts = frame(0)
                print(json.dumps({'kind': 'decoded', 'target_s': 0, 'ms': round((time.monotonic()-began)*1000), 'pts': pts}), flush=True)
                # Let startup's burst window expire; seek bytes remain cold.
                time.sleep(5.1)
                for target in [80, 104]:
                    began = time.monotonic()
                    command('seek', target, 'absolute+exact')
                    pts = frame(target)
                    print(json.dumps({'kind': 'decoded', 'target_s': target, 'ms': round((time.monotonic()-began)*1000), 'pts': pts}), flush=True)
        finally:
            p.terminate()
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()


def run(media, manifest, log):
    media = Path(media)
    total = media.stat().st_size
    class RangeServer(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def log_message(self, *args):
            pass
        def do_GET(self):
            start, end = 0, total-1
            value = self.headers.get('Range', 'bytes=0-').removeprefix('bytes=')
            a, b = value.split('-')
            start = int(a or 0)
            end = min(int(b) if b else end, end)
            print(json.dumps({'kind': 'range', 'start': start, 'end': end}), flush=True)
            try:
                time.sleep(.15)
                self.send_response(206)
                self.send_header('Content-Length', str(end-start+1))
                self.send_header('Content-Range', f'bytes {start}-{end}/{total}')
                self.send_header('Connection', os.environ.get('NVP_FIXTURE_CONNECTION', 'keep-alive'))
                self.end_headers()
                with media.open('rb') as source:
                    source.seek(start)
                    remaining = end-start+1
                    while remaining:
                        data = source.read(min(65536, remaining))
                        if not data:
                            break
                        self.wfile.write(data)
                        self.wfile.flush()
                        remaining -= len(data)
                        time.sleep(len(data)/(4*1048576))
            except (BrokenPipeError, ConnectionResetError):
                self.close_connection = True
    with http.server.ThreadingHTTPServer(('127.0.0.1', 0), RangeServer) as server:
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, daemon=True).start()
        env = dict(os.environ, NVP_SEEK_FIXTURE_URL=f'http://127.0.0.1:{server.server_port}/media',
            NVP_SEEK_FIXTURE_SIZE=str(total))
        with open(log, 'w') as output:
            result = subprocess.run(['cargo', 'test', '--manifest-path', manifest,
                'decoded_seek_latency_fixture', '--', '--ignored', '--nocapture', '--test-threads=1'],
                env=env, stdout=output, stderr=subprocess.STDOUT, timeout=150)
        server.shutdown()
        return result.returncode

if __name__ == '__main__':
    if sys.argv[1] == '--decode':
        decode(sys.argv[2])
    else:
        sys.exit(run(*sys.argv[1:]))
