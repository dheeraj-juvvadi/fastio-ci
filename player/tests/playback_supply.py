#!/usr/bin/env python3
"""Compare one slow media connection with demand-assisted 85 Mbit/s playback."""
import argparse
from collections import defaultdict
import contextlib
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
from rapid_seek_budget import BLOCKS, MEDIA_HOST, OTHER_HOST, MIB
from loopback_helper import helper_command

TOTAL=1536*MIB
BPS=85_000_000/8


class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def log_message(self,*args): pass
    def handle(self):
        with contextlib.suppress(BrokenPipeError,ConnectionResetError): super().handle()
    def do_GET(self):
        first,last=self.headers['Range'][6:].split('-')
        pos=int(first);end=int(last) if last else TOTAL-1
        with self.server.lock:
            self.server.active+=1; self.server.peak=max(self.server.peak,self.server.active)
            slot=len(self.server.ranges);self.server.ranges.append([pos,pos,end])
        self.send_response(206);self.send_header('Content-Range',f'bytes {pos}-{end}/{TOTAL}')
        self.send_header('Content-Length',str(end-pos+1));self.end_headers()
        try:
            while pos<=end:
                off=pos%65536
                size=min(65536-off,end-pos+1)
                self.wfile.write(BLOCKS[(pos//65536)%251][off:off+size])
                pos+=size
                with self.server.lock:self.server.ranges[slot][1]=pos
                time.sleep(size/self.server.speed)
        finally:
            with self.server.lock:self.server.active-=1


def measure(exe,tmp,server,mode,seconds):
    host=OTHER_HOST if mode=='unknown' else MEDIA_HOST
    slots=tmp/'slots';slots.mkdir(mode=0o700)
    ctl=tmp/'d.sock'
    env={'HOME':str(tmp),'TMPDIR':str(tmp),'PATH':'/usr/bin:/bin','NVP_TRANSFER_SLOT_DIR':str(slots),'NVP_MPV':'/usr/bin/true','NVP_DIAG':'0'}
    key='b'*40+'/0/'+str(TOTAL)
    with (tmp/'nvp.log').open('w') as log:
        daemon=subprocess.Popen(helper_command(tmp,host,exe,ctl),stdout=log,stderr=log,env=env)
        stop=threading.Event()
        lock=threading.Lock()
        state=defaultdict(float);errors=[]
        def rpc(op,**args):
            with socket.socket(socket.AF_UNIX) as s:
                s.settimeout(4);s.connect(str(ctl));s.sendall(json.dumps(dict(op=op,**args)).encode()+b'\n')
                with s.makefile('rb') as f:
                    while line:=f.readline():
                        obj=json.loads(line)
                        if 'ok' in obj: return obj
        try:
            for _ in range(200):
                if ctl.is_socket():break
                time.sleep(.02)
            rpc('embedded',on=True);rpc('open',key=key,url=f'http://{host}:{server.server_port}/movie',size_bytes=TOTAL,duration_s=TOTAL/BPS)
            for _ in range(400):
                url=rpc('proxy').get('url')
                if url:break
                time.sleep(.025)
            addr=urlsplit(url)
            def reader():
                c=http.client.HTTPConnection(addr.hostname,addr.port,timeout=6)
                try:
                    c.request('GET',addr.path,headers={'Range':'bytes=0-'})
                    r=c.getresponse(); assert r.status==206
                    pos=0
                    while not stop.is_set():
                        with lock:buffered=pos-state['played']
                        if buffered/BPS>4: time.sleep(.015);continue
                        block=r.read(65536)
                        if block != BLOCKS[(pos//65536)%251]: raise ValueError(f'byte mismatch at {pos}')
                        pos+=len(block)
                        with lock:state['read']=pos
                except Exception as e:
                    if not stop.is_set():errors.append(str(e))
                finally:c.close()
            worker=threading.Thread(target=reader,daemon=True);worker.start()
            start=time.monotonic()
            while state['read']<BPS*.75:
                assert time.monotonic()-start<12 and not errors,errors
                time.sleep(.025)
            if mode=='cooldown':
                host_key=14695981039346656037
                for b in host.encode():host_key=((host_key ^ b)*1099511628211) & ((1<<64)-1)
                (slots/f'retry-{host_key:x}').write_text(str(int(time.time())+120))
            start=prev=time.monotonic();last=0;stall=0
            while time.monotonic()-start<seconds:
                now=time.monotonic()
                with lock:
                    ahead=(state['read']-state['played'])/BPS
                    interval=now-prev
                    usable=min(ahead,interval)
                    stall+=interval-usable
                    state['played']+=usable*BPS
                    pos=state['played']/BPS
                prev=now
                if now-last>=.5:
                    report_ahead=24 if mode=='healthy' else max(0,ahead-usable)
                    line=f'position={pos:.3f} frame=1 paused={int(mode=="paused")} seeking={int(mode=="seeking")} buffer_ahead_s={report_ahead:.3f}'
                    rpc('mpv_state',key=('c'*40+'/0/-' if mode=='wrong-key' else key),line=line)
                    last=now
                assert not errors,errors
                time.sleep(.025)
            stats=rpc('stats');stop.set()
            with server.lock:ranges=[row.copy() for row in server.ranges];peak=server.peak
            # Actual payload the source has placed into TCP can exceed the split
            # by its/kernel buffers. nvp reads at most its assigned primary bound.
            wire=sum(high-low for low,high,_ in ranges)
            distinct=0;furthest=0
            for low,high,_ in sorted(ranges):
                distinct+=max(0,high-max(low,furthest));furthest=max(furthest,high)
            served=state['read']
            print(json.dumps(dict(mode=mode,trial_s=seconds,single_lane_config_Mbps=server.speed*8/1e6,
                decoder_Mbps=85,delivered_Mbps=round(served*8/(now-start)/1e6,2),
                played_s=round(pos,2),starved_s=round(stall,2),peak=peak,requests=len(ranges),
                assists=stats.get('demand_assists',0),origin_bytes=stats.get('bytes_fetched'),wire_bytes=wire,wire_overlap=wire-distinct,
                range_samples=ranges[:8],bytes_verified=int(served))),flush=True)
            for line in (tmp/'nvp.log').read_text().splitlines():
                if 'origin-assist ' in line: print(line,flush=True)
            assert peak<=4
            if mode in ('healthy','paused','seeking','unknown','wrong-key','cooldown'): assert stats.get('demand_assists',0)==0
        finally:
            stop.set()
            if daemon.poll() is None:
                daemon.terminate()
                try:daemon.wait(timeout=3)
                except subprocess.TimeoutExpired:daemon.kill();daemon.wait()


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('helper',type=Path);p.add_argument('--mode',choices=['hungry','healthy','paused','seeking','unknown','wrong-key','cooldown'],default='hungry')
    p.add_argument('--seconds',type=int,default=32);p.add_argument('--lane-mbps',type=float,default=72)
    a=p.parse_args()
    with tempfile.TemporaryDirectory(dir='/tmp',prefix='nvp-supply-') as tmp, http.server.ThreadingHTTPServer(('127.0.0.1',0),Origin) as server:
        server.lock=threading.Lock();server.speed=a.lane_mbps*1e6/8;server.active=server.peak=0;server.ranges=[]
        threading.Thread(target=server.serve_forever,daemon=True).start()
        try:measure(a.helper.resolve(),Path(tmp),server,a.mode,a.seconds)
        finally:server.shutdown()
