#!/usr/bin/env python3
"""Owned, loopback-only range origin for the Swift download tests. Prints a port."""
import fcntl
import http.server
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import tempfile
import urllib.request
import json
import re
import threading
import time

TOTAL = 2 << 20
PAYLOAD = (bytes(range(251)) * (TOTAL // 251 + 1))[:TOTAL]
MASKED = bytes(v ^ 63 for v in PAYLOAD)
lock = threading.Lock()
senders = set()


def live_response_count():
    if not senders:
        return 0
    readable, _, _ = select.select(list(senders), [], [], 0)
    disconnected = 0
    for peer in readable:
        try:
            disconnected += not peer.recv(1, socket.MSG_PEEK)
        except (ConnectionResetError, ConnectionAbortedError):
            disconnected += 1
    return len(senders) - disconnected

trace_path = os.environ.get('FASTIO_REQUEST_TRACE')
trace_epoch = time.monotonic()
trace_events = []
in_flight = {}
next_request = 0


def trace(event, **fields):
    if trace_path:
        trace_events.append(dict(event=event, ms=round((time.monotonic() - trace_epoch) * 1000, 3),
                                 run=os.getpid(), **fields))


def begin_request(opener, method, byte_range):
    global next_request
    next_request += 1
    ident = next_request
    in_flight[ident] = dict(id=ident, opener=opener, method=method, range=byte_range)
    metrics['requestPeak'] = max(metrics['requestPeak'], len(in_flight))
    counts = metrics['openers']
    counts[opener] = counts.get(opener, 0) + 1
    if trace_path and len(in_flight) > 4:
        held = []
        for number in range(4):
            try:
                with open(Path(sys.argv[2]) / f'slot-{number}', 'rb') as slot:
                    try:
                        fcntl.flock(slot, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        held.append(number)
            except FileNotFoundError:
                pass
        trace('peak-locks', held=held)
    trace('open', active=list(in_flight.values()))
    return ident


def end_request(ident, reason):
    trace('close', **in_flight.pop(ident), reason=reason)

metrics = {'openers': {}, 'peakHandlers': 0, 'active': 0, 'peak': 0, 'requestPeak': 0, 'ranges': 0, 'full': 0, 'heads': 0, 'starts': [], 'playerRead': False, 'playerError': '', 'overlap': False}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def send_bytes(self, code, data, headers=None):
        self.send_response(code)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Connection', 'close')
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(data)

    def entity(self):
        if self.path.startswith('/episode/'):
            number=int(self.path.rsplit('/',1)[1])
            return bytes([number])*65536
        if self.path.startswith('/timing-seek-'):
            return self.server.seek_payload
        if self.path.startswith('/timing-'):
            return self.server.timing_payload
        return MASKED if self.path=='/changed' else PAYLOAD

    def do_HEAD(self):
        with lock:
            metrics['heads'] += 1
            ident = begin_request('download-probe', 'HEAD', None)
        try:
            self.send_bytes(200, self.entity(), {'ETag': '"v1"', 'Accept-Ranges': 'bytes'})
        finally:
            with lock:
                end_request(ident, 'head')

    def do_GET(self):
        if self.path in ('/arm-player', '/arm-probe', '/arm-remint', '/arm-prefetch', '/arm-seek', '/startup', '/seek-alone'):
            try:
                self.server.arm_helper(self.path)
                self.send_bytes(200, b'ready')
            except Exception as error:
                self.send_bytes(500, type(error).__name__.encode())
            return
        if self.path == '/benchmark-wait':
            if not self.server.playback_done.wait(12):
                self.send_bytes(504, b'')
                return
            self.send_bytes(200, json.dumps(self.server.timings).encode())
            return
        if self.path == '/stats':
            with lock:
                body = json.dumps(metrics).encode()
            self.send_bytes(200, body)
            return
        raw = self.headers.get('Range')
        mode = self.path.strip('/')
        with lock:
            # A yielded request can leave a handler asleep between writes
            # after its peer has already closed the transfer socket.
            senders.add(self.connection)
            active = live_response_count()
            metrics['peak'] = max(active, metrics['peak'])
            metrics['peakHandlers'] = max(len(senders), metrics['peakHandlers'])
            metrics['active'] = active
            if mode == 'playback-probe':
                opener = 'playback-range' if metrics['openers'].get('playback-probe') else 'playback-probe'
            elif mode == 'playback':
                opener = 'playback-probe' if raw == 'bytes=0-0' else 'playback-range'
            elif mode in ('playback-expired', 'playback-reminted', 'prefetch', 'timing-playback', 'timing-seek-playback', 'download-expired'):
                opener = mode
            else:
                opener = 'download-segment' if self.headers.get('If-Range') else 'download-single'
            ident = begin_request(opener, 'GET', raw)
            if raw:
                metrics['ranges'] += 1
            else:
                metrics['full'] += 1
            if mode == 'playback' and metrics['active'] > 1:
                metrics['overlap'] = True
            if self.server.armed and metrics['active'] >= 4 and mode in ('valid', 'timing-seek-download'):
                self.server.armed = False
                threading.Thread(target=self.server.playback_read, daemon=True).start()
        body_finished = False
        interrupted = False
        try:
            if mode in ('playback-expired', 'download-expired'):
                self.send_bytes(403, b'')
                return
            if mode == 'throttle':
                self.send_bytes(429, b'', {'Retry-After': '42'})
                return
            payload = self.entity()
            total = len(payload)
            actual = '"v2"' if mode == 'changed' else '"v1"'
            if raw and mode not in ('ignore','changed'):
                match = re.fullmatch(r'bytes=(\d+)-(\d*)', raw)
                if not match:
                    self.send_bytes(400, b'')
                    return
                start, end = int(match[1]), int(match[2]) if match[2] else total - 1
                with lock:
                    metrics['starts'].append(start)
                if start >= total or end >= total or start > end:
                    self.send_bytes(416,b'',{'Content-Range':f'bytes */{total}'})
                    return
                self.send_response(206)
                self.send_header('Content-Range',f'bytes {start}-{end}/{total}')
            else:
                start, end = 0, total - 1
                self.send_response(200)
            self.send_header('Content-Length',str(end - start + 1))
            self.send_header('ETag', actual)
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('Connection','close')
            self.end_headers()
            chunk = 65536 if mode.startswith('timing-seek-') else 8192
            for pos in range(start, end + 1, chunk):
                time.sleep(.006)
                stop = min(end + 1, pos + chunk)
                if stop == end + 1:
                    # The next request can arrive as soon as the last byte is
                    # received. Count active bodies through that final write.
                    with lock:
                        self.wfile.write(payload[pos:stop])
                        self.wfile.flush()
                        senders.remove(self.connection)
                        metrics['active'] = live_response_count()
                        end_request(ident, 'body-finished')
                        body_finished = True
                else:
                    self.wfile.write(payload[pos:stop])
                    self.wfile.flush()
        except (OSError, ValueError):
            interrupted = True
        finally:
            if not body_finished:
                with lock:
                    senders.remove(self.connection)
                    metrics['active'] = live_response_count()
                    end_request(ident, 'interrupted' if interrupted else 'response-finished')

    def log_message(self, *args):
        pass


class Origin(http.server.ThreadingHTTPServer):
    daemon_threads = True
    armed = False
    helper = None
    temp = None
    refreshed_origin = None

    def arm_helper(self, mode):
        self.mode = mode
        self.timings = {}
        self.playback_done = threading.Event()
        if mode in ('/arm-seek', '/seek-alone'):
            self.seek_payload = self.timing_payload * 12
        if mode == '/arm-remint':
            # A 403 blocks the original authority in nvp. The fresh link
            # points to another origin while serving the same bytes.
            self.refreshed_origin = Origin(('127.0.0.1', 0), Handler)
            threading.Thread(target=self.refreshed_origin.serve_forever, daemon=True).start()
        self.temp = tempfile.TemporaryDirectory(prefix='nvp-four-', dir=os.environ.get('FASTIO_RUN_ROOT', '/tmp'))
        t = Path(self.temp.name)
        wrapper = t / 'headless'
        wrapper.write_text('#!/bin/sh\nexec /opt/homebrew/bin/mpv "$@" --vo=null --ao=null --audio=no --no-config\n')
        wrapper.chmod(0o700)
        slotdir = Path(sys.argv[2])
        slotdir.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.ctl = t / 'ctl'
        env = {'HOME':str(t),'TMPDIR':str(t),'PATH':'/bin:/usr/bin:/opt/homebrew/bin',
               'NVP_TRANSFER_SLOT_DIR':str(slotdir),'NVP_PARENT_PID':str(os.getpid()),
               'NVP_CACHE_DIR':str(t/'cache'),'NVP_MPV':str(wrapper),'NSAppSleepDisabled':'YES'}
        sb = ('(version 1)(allow default)(deny network-outbound)(allow network-outbound (remote ip "localhost:*"))'
              '(deny network-inbound)(allow network-inbound (local ip "localhost:*"))'
              f'(allow network-inbound (local unix-socket (subpath "{t.resolve()}")))'
              f'(allow network-outbound (remote unix-socket (subpath "{t.resolve()}")))')
        self.helper_log = open(trace_path + f'.nvp-{os.getpid()}', 'w') if trace_path else None
        self.helper = subprocess.Popen(['/usr/bin/sandbox-exec','-p',sb,sys.argv[1],'daemon','--control',str(self.ctl)],
             env=env,stdout=subprocess.DEVNULL,stderr=self.helper_log or subprocess.DEVNULL)
        until = time.monotonic()+12
        while not self.ctl.exists():
            if self.helper.poll() is not None or time.monotonic()>until:
                raise RuntimeError('private helper did not start')
            time.sleep(.05)
        assert self.operation(op='transfer_slots',directory=str(slotdir)).get('ok')
        assert self.operation(op='embedded', on=mode != '/startup').get('ok')
        if mode in ('/startup', '/seek-alone'):
            threading.Thread(target=self.playback_read, daemon=True).start()
        else:
            self.armed = True

    def operation(self,**args):
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(8)
            s.connect(str(self.ctl))
            s.sendall(json.dumps(args).encode()+b'\n')
            f=s.makefile('rb')
            while True:
                line=f.readline()
                if not line:raise RuntimeError('helper closed')
                answer=json.loads(line)
                if 'ok' in answer:return answer

    def playback_read(self):
        try:
            trace('playback-start')
            key = 'a' * 40 + '/-/-'
            path = {'/arm-probe': 'playback-probe', '/arm-remint': 'playback-expired',
                    '/arm-prefetch': 'prefetch', '/startup': 'timing-playback',
                    '/arm-seek': 'timing-seek-playback', '/seek-alone': 'timing-seek-playback',
                    }.get(self.mode, 'playback')
            seek = path == 'timing-seek-playback'
            size = len(self.seek_payload) if seek else len(self.timing_payload) if path == 'timing-playback' else TOTAL
            args = dict(op='open', key=key, url=self.origin_url(path), start=0, duration_s=120)
            if self.mode != '/arm-probe':
                args['size_bytes'] = size
            if self.mode == '/startup':
                self.wait_for_first_frame(args)
                return
            if self.mode == '/arm-prefetch':
                assert self.operation(op='prefetch', key=key, url=self.origin_url(path), at=0, bytes=4096).get('ok')
                self.wait_for_opener('prefetch')
                with lock:
                    metrics['playerRead'] = True
                return
            assert self.operation(**args).get('ok')
            if self.mode == '/arm-remint':
                self.wait_for_opener('playback-expired')
                trace('playback-remint')
                assert self.operation(op='swap_url', key=key, url=self.refreshed_origin.origin_url('playback-reminted')).get('ok')
            until=time.monotonic()+8
            while time.monotonic()<until:
                url=self.operation(op='proxy').get('url')
                if url:break
                time.sleep(.025)
            else:raise RuntimeError('proxy deadline')
            expected = self.seek_payload if seek else PAYLOAD
            self.read_proxy(url, 'bytes=0-4095', expected[:4096])
            if seek:
                assert self.operation(op='mpv_state', line='frame=1 position=0 paused=0').get('ok')
                offset = size // 2
                with lock:
                    active_downloads = sum(req['opener'] == 'download-segment' for req in in_flight.values())
                    trace('seek-start', active_downloads=active_downloads)
                if self.mode == '/arm-seek':
                    assert active_downloads > 0, 'seek must start while downloading'
                started = time.monotonic()
                self.read_proxy(url, f'bytes={offset}-', expected[offset:offset + 4096])
                name = 'seek' if self.mode == '/arm-seek' else 'seek-alone'
                self.timings[name] = (time.monotonic() - started) * 1000
            trace('playback-first-bytes')
            with lock:metrics['playerRead']=True
        except Exception as error:
            with lock:metrics['playerError']=type(error).__name__
        finally:
            self.playback_done.set()

    @staticmethod
    def read_proxy(url, byte_range, expected):
        request = urllib.request.Request(url, headers={'Range': byte_range})
        with urllib.request.urlopen(request, timeout=10) as response:
            assert response.read(len(expected)) == expected

    def origin_url(self, path):
        return f'http://127.0.0.1:{self.server_port}/{path}'

    def wait_for_opener(self, opener):
        until = time.monotonic() + 8
        while time.monotonic() < until:
            with lock:
                if metrics['openers'].get(opener):
                    return
            time.sleep(.01)
        raise RuntimeError('origin request deadline')

    def wait_for_first_frame(self, args):
        with socket.socket(socket.AF_UNIX) as connection:
            connection.settimeout(10)
            connection.connect(str(self.ctl))
            start = time.monotonic()
            connection.sendall(json.dumps(args).encode() + b'\n')
            with connection.makefile('rb') as answers:
                for line in answers:
                    message = json.loads(line)
                    if message.get('event') == 'first_frame':
                        self.timings['startup'] = (time.monotonic() - start) * 1000
                        return
                    if message.get('ok') is False or message.get('event') == 'stall':
                        break
        raise RuntimeError('player closed before first frame')

    def cleanup(self):
        if self.helper and self.helper.poll() is None:
            self.helper.terminate()
            try:self.helper.wait(timeout=3)
            except subprocess.TimeoutExpired:self.helper.kill();self.helper.wait()
        if self.refreshed_origin:
            self.refreshed_origin.shutdown()
            self.refreshed_origin.server_close()
        if self.temp:self.temp.cleanup()
        if getattr(self, 'helper_log', None): self.helper_log.close()
        if trace_path:
            with open(trace_path, 'a') as log:
                for event in trace_events:
                    print(json.dumps(event), file=log)


if __name__ == '__main__':
    origin = Origin(('127.0.0.1',0), Handler)
    if os.environ.get('FASTIO_TIMING_MEDIA'):
        origin.timing_payload = Path(os.environ['FASTIO_TIMING_MEDIA']).read_bytes()
    def stop(_signal,_frame):
        raise SystemExit()
    signal.signal(signal.SIGTERM,stop)
    try:
        print(origin.server_port,flush=True)
        origin.serve_forever()
    finally:
        origin.cleanup()
        origin.server_close()
