#!/usr/bin/env python3
"""Play a movie whose single origin lane is slower than its bitrate.

The synthetic player behaves like the embedded one: an empty buffer pauses the
picture until a refill, and a state line every two seconds reports
`buffering=1` meanwhile. Each lane of the loopback origin is capped, two lanes
together outrun the movie, so the result shows whether the helper keeps its
second lane through the underrun it is meant to end. Real lanes can share one
bottleneck, so this measures the helper's decisions and not the internet's speed.

`--resume` starts half way in. As in mpv, the state line then says `frame=0
seeking=1` until the first picture, which waits for `--reserve` seconds.
"""
import argparse
import http.client
import http.server
import json
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import urlsplit

import playback_supply as supply
from loopback_helper import helper_command

TOTAL = supply.TOTAL
KEY = 'b' * 40 + '/0/' + str(TOTAL)
REPORT_S = 2.0


def measure(exe: Path, tmp: Path, server, a) -> dict:
    bps = a.movie_mbps * 1e6 / 8
    slots = tmp / 'slots'
    slots.mkdir(mode=0o700)
    ctl = tmp / 'd.sock'
    env = {'HOME': str(tmp), 'TMPDIR': str(tmp), 'PATH': '/usr/bin:/bin',
           'NVP_TRANSFER_SLOT_DIR': str(slots), 'NVP_MPV': '/usr/bin/true', 'NVP_DIAG': '0'}
    log_path = tmp / 'nvp.log'
    lock = threading.Lock()
    stop = threading.Event()
    errors = []
    origin = int(TOTAL * a.resume) // 65536 * 65536
    state = {'read': origin, 'played': float(origin)}

    def rpc(op, **args):
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(4)
            s.connect(str(ctl))
            s.sendall(json.dumps(dict(op=op, **args)).encode() + b'\n')
            with s.makefile('rb') as f:
                for line in f:
                    reply = json.loads(line)
                    if 'ok' in reply:
                        return reply
        raise RuntimeError(f'no reply to {op}')

    with log_path.open('w') as log:
        daemon = subprocess.Popen(helper_command(tmp, supply.MEDIA_HOST, exe, ctl),
                                  stdout=log, stderr=log, env=env)
        try:
            for _ in range(250):
                if ctl.is_socket():
                    break
                time.sleep(.02)
            rpc('embedded', on=True)
            rpc('open', key=KEY, url=f'http://{supply.MEDIA_HOST}:{server.server_port}/movie',
                size_bytes=TOTAL, duration_s=TOTAL / bps, start=origin / bps)
            for _ in range(400):
                url = rpc('proxy').get('url')
                if url:
                    break
                time.sleep(.025)
            address = urlsplit(url)

            def reader():
                c = http.client.HTTPConnection(address.hostname, address.port, timeout=15)
                try:
                    c.request('GET', address.path, headers={'Range': f'bytes={origin}-'})
                    r = c.getresponse()
                    assert r.status == 206, r.status
                    position = origin
                    while not stop.is_set():
                        with lock:
                            buffered = position - state['played']
                        if buffered / bps > a.player_buffer:
                            time.sleep(.015)
                            continue
                        block = r.read(65536)
                        if block != supply.BLOCKS[(position // 65536) % 251]:
                            raise ValueError(f'byte mismatch at {position}')
                        position += len(block)
                        with lock:
                            state['read'] = position
                except Exception as error:  # reported by the main thread
                    if not stop.is_set():
                        errors.append(repr(error))
                finally:
                    c.close()

            threading.Thread(target=reader, daemon=True).start()
            opened = previous = time.monotonic()
            reported = 0.0
            first_picture = None
            waiting = True
            stalled = 0.0
            stalls = 0
            while (now := time.monotonic()) - opened < a.seconds:
                assert not errors, errors
                interval, previous = now - previous, now
                with lock:
                    ahead = (state['read'] - state['played']) / bps
                    if waiting and ahead >= (1.0 if first_picture else a.reserve):
                        waiting = False
                        first_picture = first_picture or now
                    if waiting:
                        stalled += interval if first_picture else 0
                    else:
                        step = min(ahead, interval)
                        state['played'] += step * bps
                        ahead -= step
                        if ahead <= 0.02:
                            waiting = True
                            stalls += 1
                    position_s = state['played'] / bps
                if now - reported >= REPORT_S:
                    # The app sends this line on a fixed two second beat.
                    frame = int(first_picture is not None)
                    rpc('mpv_state', key=KEY, line=(
                        f'position={position_s:.3f} frame={frame} buffering={int(waiting)} '
                        f'paused=0 seeking={int(not frame and origin > 0)} buffer_ahead_s={ahead:.3f}'))
                    reported = now
                time.sleep(.02)
            stats = rpc('stats')
            stop.set()
            with server.lock:
                ranges = [row.copy() for row in server.ranges]
                peak = server.peak
        finally:
            stop.set()
            daemon.terminate()
            try:
                daemon.wait(timeout=3)
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait()
    lines = log_path.read_text().splitlines()
    watched = a.seconds - ((first_picture or opened + a.seconds) - opened)
    return dict(
        helper=exe.name, lane_Mbps=a.lane_mbps, movie_Mbps=a.movie_mbps, trial_s=a.seconds,
        first_picture_s=round((first_picture or 0) - opened, 2) if first_picture else None,
        played_s=round((state['played'] - origin) / bps, 1), stalls=stalls, stalled_s=round(stalled, 1),
        stalled_share=round(stalled / watched, 3) if watched > 0 else None,
        peak_connections=peak, requests=len(ranges), assists=stats.get('demand_assists', 0),
        assist_cancels=sum('origin-assist-cancel' in line for line in lines),
        reopens=sum('origin-reopen reason=decoder-starved' in line for line in lines),
        verified_MB=round((state['read'] - origin) / 1e6, 1),
        log=[line for line in lines if 'origin-assist' in line or 'starv' in line][:a.log_lines])


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('helper', type=Path)
    p.add_argument('--seconds', type=float, default=45)
    p.add_argument('--lane-mbps', type=float, default=45)
    p.add_argument('--movie-mbps', type=float, default=60)
    p.add_argument('--resume', type=float, default=0, help='start at this fraction of the movie')
    p.add_argument('--reserve', type=float, default=1.0, help='seconds needed for the first picture')
    p.add_argument('--player-buffer', type=float, default=10, help='seconds the demuxer reads ahead')
    p.add_argument('--max-connections', type=int, default=4)
    p.add_argument('--max-stalled-share', type=float, help='fail when more of the trial is spent waiting')
    p.add_argument('--log-lines', type=int, default=0)
    a = p.parse_args()
    with tempfile.TemporaryDirectory(dir='/tmp', prefix='nvp-underrun-') as folder, \
            http.server.ThreadingHTTPServer(('127.0.0.1', 0), supply.Origin) as server:
        server.lock = threading.Lock()
        server.speed = a.lane_mbps * 1e6 / 8
        server.active = server.peak = 0
        server.ranges = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            result = measure(a.helper.resolve(), Path(folder), server, a)
        finally:
            server.shutdown()
    print(json.dumps(result), flush=True)
    assert result['peak_connections'] <= a.max_connections, 'too many connections'
    if a.max_stalled_share is not None:
        assert result['stalled_share'] is not None and result['stalled_share'] <= a.max_stalled_share, 'stalled too long'
