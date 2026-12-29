#!/usr/bin/env python3
"""Drive open-ended player range reads through a release nvp and a loopback CDN fixture."""
from loopback_helper import helper_command

import argparse
import contextlib
import http.client
import http.server
import json
from pathlib import Path
import signal
import socket
import statistics
import subprocess
import tempfile
import threading
import time
from urllib.parse import urlsplit

MIB = 1048576
TOTAL = 1536 * MIB
MEDIA_HOST = 'fixture.apac.tb-cdn.pw'
OTHER_HOST = 'fixture.invalid'
STARTS = [240, 700, 120, 550, 860, 380, 1040, 180, 1230, 610]
BLOCKS = [bytes([i])*65536 for i in range(251)]


class Media(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def handle(self):
        with self.server.lock:
            self.server.opened += 1
            self.server.live += 1
            self.server.peak = max(self.server.live, self.server.peak)
        try:
            with contextlib.suppress(BrokenPipeError, ConnectionResetError): super().handle()
        finally:
            with self.server.lock: self.server.live -= 1

    def do_GET(self):
        first, last = self.headers.get('Range', 'bytes=0-')[6:].split('-')
        pos, end = int(first), min(int(last) if last else TOTAL-1, TOTAL-1)
        with self.server.lock: self.server.ranges.append((pos, end))
        if self.server.throttle and pos >= 240*MIB:
            self.send_response(429)
            self.send_header('Retry-After', '45')
            self.send_header('Content-Length', '0')
            self.end_headers()
            self.server.saw_429.set()
            return
        self.send_response(206)
        self.send_header('Content-Range', f'bytes {pos}-{end}/{TOTAL}')
        self.send_header('Content-Length', str(end-pos+1))
        self.end_headers()
        while pos <= end:
            off = pos % 65536
            size = min(65536-off, end-pos+1)
            self.wfile.write(BLOCKS[(pos//65536)%251][off:off+size])
            pos += size
            time.sleep(.004)

    def log_message(self, *args): pass


def trial(exe, server, tmp, host):
    ctl = tmp/'d.sock'
    (tmp/'slots').mkdir(mode=0o700)
    env = {'HOME':str(tmp),'PATH':'/usr/bin:/bin','TMPDIR':str(tmp),'NVP_DIAG':'0','NVP_MPV':'/usr/bin/true',
           'NVP_TRANSFER_SLOT_DIR':str(tmp/'slots')}
    with (tmp/'nvp.log').open('w') as log:
        daemon = subprocess.Popen(helper_command(tmp, host, exe, ctl),
                                  env=env,stdout=log,stderr=log)
        def call(op, **args):
            with socket.socket(socket.AF_UNIX) as s:
                s.settimeout(5)
                s.connect(str(ctl))
                s.sendall(json.dumps(dict(op=op, **args)).encode()+b'\n')
                with s.makefile('rb') as reader:
                    while line := reader.readline():
                        reply=json.loads(line)
                        if 'ok' in reply: return reply
        try:
            for _ in range(200):
                if ctl.is_socket(): break
                time.sleep(.02)
            assert call('embedded',on=True)['ok']
            assert call('open',key='a'*40+'/0/'+str(TOTAL),url=f'http://{host}:{server.server_port}/movie',size_bytes=TOTAL,duration_s=1700)['ok']
            for _ in range(500):
                url=call('proxy').get('url')
                if url: break
                time.sleep(.02)
            assert url, 'Proxy did not become ready'
            addr=urlsplit(url)
            def read(at, size):
                conn=http.client.HTTPConnection(addr.hostname,addr.port,timeout=85)
                began=time.monotonic()
                try:
                    conn.request('GET',addr.path,headers={'Range':f'bytes={at}-','Connection':'close'})
                    resp=conn.getresponse()
                    assert resp.status==206 and resp.getheader('Content-Range','').startswith(f'bytes {at}-')
                    data=resp.read(65536)
                    assert data == BLOCKS[(at//65536)%251]
                    elapsed=(time.monotonic()-began)*1000
                    offset=at+len(data)
                    while offset<at+size:
                        assert resp.read(65536)==BLOCKS[(offset//65536)%251]
                        offset+=65536
                    return round(elapsed,1), round((time.monotonic()-began)*1000,1)
                finally: conn.close()
            read(0, MIB)
            assert call('mpv_state',line='position=1 frame=1')['ok']
            time.sleep(.5)
            if server.throttle:
                conn = http.client.HTTPConnection(addr.hostname, addr.port, timeout=5)
                try:
                    conn.request('GET',addr.path,headers={'Range':f'bytes={240*MIB}-'})
                    assert server.saw_429.wait(5), 'No media 429 was reached'
                    deadline = time.monotonic()+5
                    while time.monotonic() < deadline:
                        health = call('stats')
                        if (health.get('origin_throttle_remaining_s') or 0) >= 35: break
                        time.sleep(.05)
                    else: raise AssertionError(f'No Retry-After countdown: {health}')
                    with server.lock: before = len(server.ranges)
                    time.sleep(3)
                    with server.lock: assert len(server.ranges)==before, 'Origin retried during explicit cooldown'
                    print(json.dumps({'status':429,'retry_after_s':45,
                        'observed_countdown_s':health['origin_throttle_remaining_s'],'requests_during_3s_cooldown':0}),flush=True)
                finally: conn.close()
                return
            samples=[]
            for offset in STARTS:
                latency, continuous=read(offset*MIB,4*MIB)
                with server.lock:
                    requests=sum(offset*MIB<=start<(offset+5)*MIB for start, _ in server.ranges)
                samples.append({'offset_MiB':offset,'first_64KiB_ms':latency,'contiguous_4MiB_ms':continuous,'requests':requests})
                print(json.dumps(samples[-1]),flush=True)
                time.sleep(1.7)
            durations=sorted(row['first_64KiB_ms'] for row in samples)
            body_times=sorted(row['contiguous_4MiB_ms'] for row in samples)
            print(json.dumps({'seeks':len(samples),'body_p50_ms':round(statistics.median(body_times),2),'body_p95_ms':body_times[-1],'body_worst_ms':max(body_times),'p50_ms':round(statistics.median(durations),2),
                'p95_ms':durations[-1],'worst_ms':max(durations),'requests_per_seek':sum(r['requests'] for r in samples)/len(samples),
                'upstream_tcp_starts':server.opened,'peak_connections_at_origin':server.peak}),flush=True)
            assert server.peak<=4, 'Exceeded shared connection goal'
            if host == OTHER_HOST:
                assert max(body_times)>20_000, 'Unknown host unexpectedly skipped conservative rolling-minute pacing'
                assert sum(row['requests'] for row in samples)==2*len(samples)
            if server.assert_media:
                assert max(body_times)<5000, 'Loopback media seek stalled'
                assert all(row['requests']==1 for row in samples), 'Media seek split into extra requests'
        except Exception:
            # Fixture contains no account data. Print only bounded diagnostics.
            print('\n'.join((tmp/'nvp.log').read_text().splitlines()[-12:]),flush=True)
            raise
        finally:
            if daemon.poll() is None:
                daemon.send_signal(signal.SIGTERM)
                try: daemon.wait(timeout=4)
                except subprocess.TimeoutExpired: daemon.kill();daemon.wait()


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('helper',type=Path)
    parser.add_argument('--assert-media',action='store_true',help='Require one GET per seek and under five seconds for each 4 MiB read.')
    parser.add_argument('--unknown-host',action='store_true',help='Use a synthetic third-party host with conservative pacing.')
    parser.add_argument('--verify-429',action='store_true',help='Verify actual Retry-After handling on a user seek instead of benchmarking.')
    args=parser.parse_args()
    with tempfile.TemporaryDirectory(dir='/tmp',prefix='nvp-rapid-') as directory:
        with http.server.ThreadingHTTPServer(('127.0.0.1',0),Media) as server:
            server.assert_media=args.assert_media
            server.throttle=args.verify_429
            server.saw_429=threading.Event()
            server.lock=threading.Lock()
            server.opened=server.live=server.peak=0
            server.ranges=[]
            threading.Thread(target=server.serve_forever,daemon=True).start()
            try: trial(args.helper.resolve(),server,Path(directory),OTHER_HOST if args.unknown_host else MEDIA_HOST)
            finally: server.shutdown()
