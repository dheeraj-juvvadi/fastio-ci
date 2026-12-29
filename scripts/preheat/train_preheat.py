#!/usr/bin/env python3
"""Train Fastio's shared 14 → 24 → 1 scorer with an extra NO_CLICK logit.

    python3 scripts/preheat/train_preheat.py --write-swift
    python3 scripts/preheat/eval_preheat.py

NumPy only. Downloads stay in memory. A failed download is an error, never a
silent change of training data. Use --synthetic-only explicitly for offline work.
Balabit records remote-desktop events, *not* target geometry. We translate a
random Fastio layout around each click with a random within-target offset.
The same placement rule is used for the last point of non-click movements.
No endpoint, elapsed-to-click time or future sample is an input feature.

Fülöp, Kovács, Kurics & Windhager-Pokol (2016), Balabit Mouse Dynamics
Challenge data set, https://github.com/balabit/Mouse-Dynamics-Challenge
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import math
import os
from pathlib import Path
import re
import time
from urllib.request import urlopen

# The matrices are tiny. Thread startup dominates a 14-column matrix multiply.
os.environ["OPENBLAS_NUM_THREADS"] = "1"
os.environ["MKL_NUM_THREADS"] = "1"
import numpy as np

SWIFT = (Path(__file__).resolve().parents[2] /
         "fastio/Sources/Fastio/Core/Preheat/PreheatPredictor.swift")
REVISION = "d00d6f779254a2a917deeab4a5b7a9e8643bd91e"
# Split by user before segmentation. Includes fast and batched RDP clients.
TRAIN = ("7/1060325796", "7/6668463071", "20/2372891077", "20/0214655159",
         "12/2144641057", "16/6961018175")
TEST = ("9/4373781904", "9/0335985747", "35/3412209090")
N, H, REJECT = 14, 24, 20  # pad training batches only, no Swift candidate cap
ENTER, EXIT, SCROLL, GAP = .72, .35, .250, .180
HORIZONS = (300, 200, 150, 100)


@dataclass
class Trace:
    points: np.ndarray  # x, y, seconds relative to press (or end of negative)
    rects: np.ndarray   # center x, center y, width, height; width 0 means padding
    label: int
    kind: str
    layout: str
    scroll: float = -math.inf
    recorded: bool = False

    def since_scroll(self, t):
        elapsed = t-self.scroll
        # Synthetic wheel/momentum events arrive every 72 ms starting at t0.
        return elapsed % .072 if self.kind == "scroll" else elapsed


def layout(rng, style=None):
    """Tight shelves, rail and stream list, with independent scale and gaps."""
    style = style or rng.choice(("grid", "rail", "rows", "mixed"), p=(.54, .17, .11, .18))
    r = np.zeros((REJECT, 4))
    if style in ("grid", "mixed"):
        w = rng.uniform(115, 195)
        h = w * rng.uniform(1.38, 1.83)
        dx, dy = w + rng.uniform(6, 19), h + rng.uniform(9, 52)
        cols = 5 if style == "grid" else 4
        for i in range(cols * 4):
            r[i] = (i % cols * dx, i // cols * dy, w, h)
        if style == "mixed":
            for j in range(4):
                r[16+j] = (-w/2-46, 1.5*dy+(j-1.5)*56, 68, 48)
    else:
        w = rng.choice((68., 76., 180.)) if style == "rail" else rng.uniform(255, 430)
        h = rng.uniform(42, 55) if style == "rail" else rng.uniform(58, 94)
        step = h + rng.uniform(0, 10)
        for i in range(rng.integers(5, 11)):
            r[i] = (0, i*step, w, h)
    r *= rng.uniform(.78, 1.24)
    label = int(rng.integers(np.count_nonzero(r[:, 2])))
    return r, label, style


def balabit(sessions, seed):
    """Segment moves without interpolation. Do not mix drags or scrolls into clicks."""
    rng = np.random.default_rng(seed)
    for session in sessions:
        user, sid = session.split("/")
        url = (f"https://raw.githubusercontent.com/balabit/Mouse-Dynamics-Challenge/"
               f"{REVISION}/training_files/user{user}/session_{sid}")
        for attempt in range(3):
            try:
                with urlopen(url, timeout=25) as f:
                    data = f.read().decode("utf-8").splitlines()
                if not data[0].startswith("record timestamp,client timestamp,"):
                    raise ValueError(f"Unexpected data format in {session}")
                break
            except OSError:
                if attempt == 2:
                    raise
                time.sleep(1)
        moves, scroll = [], -math.inf
        for i in range(1, len(data)):
            _, ts, button, state, x, y = data[i].split(",")
            t, x, y = float(ts), float(x), float(y)
            gap = t - moves[-1][2] if moves else 0
            if moves and (state != "Move" or gap > GAP or gap < 0):
                # Exclude click bursts, stale endpoints and drags. Idle negatives
                # have at least 600 ms to the next recorded event, including clicks.
                click = (button == "Left" and state == "Pressed" and 0 <= gap <= .35
                         and i+1 < len(data) and ",Left,Released," in data[i+1])
                idle = gap >= .60
                if len(moves) >= 7 and (click or idle):
                    end = t if click else moves[-1][2]
                    p = np.array(moves, dtype=float)
                    p[:, 2] -= end
                    p = p[p[:, 2] >= -1.2]
                    if len(p) >= 7 and np.linalg.norm(np.ptp(p[:, :2], axis=0)) >= 30:
                        r, yid, style = layout(rng)
                        anchor = (x, y) if click else p[-1, :2]
                        offset = rng.uniform(-.45, .45, 2)*r[yid, 2:]
                        p[:, :2] += r[yid, :2] + offset - anchor
                        yield Trace(p, r, yid if click else REJECT, "click" if click else "idle",
                                    style, scroll-end, recorded=True)
                moves = []
            if button == "Scroll":
                scroll = t
            if state == "Move" and t-scroll >= SCROLL:
                if moves and moves[-1][2] == t:  # client clock batches packets
                    moves[-1] = (x, y, t)
                else:
                    moves.append((x, y, t))


def minimum_jerk(u):
    u = np.clip(u, 0, 1)
    return u**3 * (10 + u*(-15 + 6*u))


def synthetic(seed, count):
    """Fitts timing, minimum jerk, speed-dependent gain and corrective movements.

    The gain is an approximation to an accelerated pointer, not a reconstruction
    of the macOS transfer function. Browse negatives sometimes slow down, too.
    """
    rng = np.random.default_rng(seed)
    for i in range(count):
        kind = ("click", "click", "click", "click", "pass", "browse", "scroll")[i % 7]
        r, label, style = layout(rng)
        center, size = r[label, :2], r[label, 2:]
        endpoint = center + np.clip(rng.normal(0, .17, 2), -.46, .46)*size
        angle = rng.uniform(-math.pi, math.pi)
        if style == "rail":
            angle = math.pi + rng.normal(0, .40)
        direction = np.array([math.cos(angle), math.sin(angle)])
        lateral = np.array([-direction[1], direction[0]])
        distance = rng.uniform(140, 990)
        width = np.dot(size, abs(direction))
        duration = np.clip(rng.uniform(.16, .26) + rng.uniform(.095, .175) *
                           math.log2(1 + distance/width), .31, .88)
        hz = rng.choice((60, 75, 90, 120, 144))
        u = np.linspace(0, 1, round(duration*hz)+1)
        u[1:-1] += rng.uniform(-.14, .14, len(u)-2)/(len(u)-1)
        if kind in ("pass", "browse"):
            speed = rng.uniform(440, 2650)
            travel = duration * speed
            f = u
            bend = rng.uniform(-.015, .015)
            if kind == "browse":
                f = u + rng.uniform(.25, .97)*np.sin(2*math.pi*u)/(2*math.pi)
                bend = rng.uniform(-.26, .26)
            p = (center + travel*(f[:, None]-.5)*direction
                 + travel*bend*np.sin(2*math.pi*u[:, None])*lateral)
            if kind == "browse":
                p += rng.normal(0, .65, p.shape)
        else:
            f = minimum_jerk(u)
            v = np.diff(f)*distance/np.diff(u)/duration
            gain = 1 + rng.uniform(.2, 1.55)*(v/(v+rng.uniform(350, 1250)))**2
            f = np.r_[0., np.cumsum(np.diff(f)*gain)]
            f /= f[-1]
            # An initial ballistic lobe may overshoot, followed by a late
            # correction. The correction also moves off the original ray.
            correction = minimum_jerk((u-rng.uniform(.60, .85))/.15)
            correction /= correction[-1]
            overshoot = rng.uniform(-.045, .082) if rng.random() < .47 else 0.
            f += overshoot*(f-correction)
            bend = distance*rng.normal(0, .041)*np.sin(math.pi*f)
            bend += rng.normal(0, 5)*(f-correction)
            p = endpoint + distance*(f[:, None]-1)*direction + bend[:, None]*lateral
            p += rng.normal(0, rng.uniform(.04, .50), p.shape)*np.sin(math.pi*u[:, None])
        dwell = rng.uniform(.018, .107) if kind == "click" else 0.
        t = duration*(u-1)-dwell
        # Simulated momentum sends repeated scrolls through the entire motion.
        yield Trace(np.column_stack((p, t)), r, label if kind == "click" else REJECT,
                    kind, style, t[0] if kind == "scroll" else -math.inf)


def features(p, r, since_scroll):
    """Vectorized twin of PreheatPredictor. p is [batch, 16, 3], oldest first.
    Until the ring fills, pad on the left with the first point. Zero-duration
    differences are ignored. The last seven points always have distinct times.
    """
    x, y, t = p.transpose(2, 0, 1)
    dt = np.maximum(1e-6, t[:, 3:]-t[:, :-3])
    vx = (x[:, 3:]-x[:, :-3])/dt
    vy = (y[:, 3:]-y[:, :-3])/dt
    speeds = np.hypot(vx, vy)
    peak = np.maximum(1e-6, speeds.max(axis=1))
    v = speeds[:, -1]
    ux, uy = vx[:, -1]/np.maximum(v, 1e-6), vy[:, -1]/np.maximum(v, 1e-6)
    a = (v-vx[:, -4]*ux-vy[:, -4]*uy)*2/(dt[:, -1]+dt[:, -4])
    ratio = v/peak
    # Velocity averaged over a short chord lags the instantaneous velocity.
    now = np.maximum(0, v + np.minimum(0, a)*dt[:, -1]*.5)
    stop = np.minimum(.4*now, now**2/(2*np.maximum(-a, 1e-6)))
    dx, dy = np.diff(x[:, -6:]), np.diff(y[:, -6:])
    norm = np.maximum(1e-6, np.hypot(dx, dy))
    dx, dy = dx/norm, dy/norm
    turns = 1 - (dx[:, 1:]*dx[:, :-1]+dy[:, 1:]*dy[:, :-1]).mean(axis=1)
    # Finite difference of three consecutive two-step velocity estimates.
    def jerk(z):
        d = np.diff(z[:, -7::2])/np.maximum(1e-6, np.diff(t[:, -7::2]))
        return d[:, 2]-2*d[:, 1]+d[:, 0]
    rough = np.hypot(jerk(x), jerk(y))/peak
    cx, cy, width, height = r.transpose(2, 0, 1)
    valid = width > 0
    w, h = np.maximum(width, 1), np.maximum(height, 1)
    diag = np.hypot(w, h)
    qx, qy = cx-x[:, -1:], cy-y[:, -1:]
    d = np.hypot(qx, qy)
    edge = np.hypot(np.maximum(abs(qx)-w/2, 0), np.maximum(abs(qy)-h/2, 0))
    sx, sy = qx-(ux*stop)[:, None], qy-(uy*stop)[:, None]
    rest = np.hypot(np.maximum(abs(sx)-w/2, 0), np.maximum(abs(sy)-h/2, 0))
    error = rest/diag + .35*np.hypot(sx/w, sy/h)
    ux, uy = ux[:, None], uy[:, None]
    cos = (qx*ux+qy*uy)/np.maximum(d, 1e-6)
    miss = abs(qy*ux-qx*uy)/np.maximum(abs(uy)*w+abs(ux)*h, 1e-6)
    angle = cos-np.minimum(3, miss)
    rank = np.where(valid, error+.15*(1-angle), np.inf)
    first, second = np.partition(rank, 1, axis=1)[:, :2].T
    margin = np.where(rank == first[:, None], second[:, None], first[:, None]) - rank
    margin[~np.isfinite(second)] = 0
    approach, dwell = np.zeros_like(d), np.zeros_like(d)
    for k in range(10, 16):
        ax, ay = cx-x[:, k:k+1], cy-y[:, k:k+1]
        sq = ax**2+ay**2
        if k != 10:
            approach += (sq < previous)
        previous = sq
        dwell += (abs(ax) <= w/2) & (abs(ay) <= h/2)
    a100 = np.clip(.1*a/peak, -2, 2)
    out = np.empty((*d.shape, N), dtype=np.float32)
    out[:, :, 0] = np.minimum(4, (d+edge)*.5/diag)
    out[:, :, 1] = np.minimum(5, np.log2(1+d*d/np.maximum(abs(qx)*w+abs(qy)*h, 1e-6)))
    out[:, :, 2] = angle
    out[:, :, 3] = np.minimum(4, error)
    out[:, :, 4] = ratio[:, None]
    out[:, :, 5] = a100[:, None]
    out[:, :, 6] = np.minimum(3, 6*np.sqrt(np.maximum(0, 2*turns[:, None])))
    out[:, :, 7] = np.clip(np.ceil(20*d/np.maximum(v[:, None], 1e-6)), 1, 8)/8
    out[:, :, 8] = (edge == 0)*(1+dwell/6*np.maximum(-a100[:, None], 0))
    out[:, :, 9] = approach/5
    out[:, :, 10] = np.clip(margin, -2, 2)
    out[:, :, 11] = np.minimum(3, abs(ux)*abs(sy)/h+abs(uy)*abs(sx)/w)
    out[:, :, 12] = np.minimum(3, 3*np.sqrt(rough[:, None]))
    out[:, :, 13] = np.clip(since_scroll[:, None], 0, 1)
    # A straight constant-speed sweep has no evidence of an intended stop.
    eligible = (since_scroll >= SCROLL) & (ratio < .965) & (a < 0) & (v > 1e-6)
    return out, valid, eligible


def batches(traces, sample=False, batch_size=1024):
    """Yield causal windows. For training subsample correlated neighbors, while
    evaluation visits EVERY move and can count even one false start as a miss.
    """
    batch = []
    rng = np.random.default_rng(1326)

    def pack(batch):
        ids, indices = np.asarray(batch).T
        p = np.stack([traces[i].points[np.maximum(0, j+OFFSETS)] for i, j in batch])
        r = np.stack([traces[i].rects for i in ids])
        since = np.array([traces[i].since_scroll(t) for i, t in zip(ids, p[:, -1, 2])])
        return (ids, indices, *features(p, r, since))

    OFFSETS = np.arange(-15, 1)
    for i, trace in enumerate(traces):
        if len(trace.points) < 7:
            continue
        if sample:
            # Include an earlier, usually still-accelerating negative.
            probe = -np.array([.50, .30, .20, .15, .10, .045]) + rng.uniform(-.024, .024, 6)
            if trace.recorded:
                # Cover the full high-rate recording, including transient stops
                # well before a click. Keep every other sample to limit overlap.
                probe = trace.points[6::2, 2]
            elif trace.kind == "browse":
                # A wandering pointer can briefly look just like homing. Train
                # on the entire pass, including the slow middle of the arc.
                probe = trace.points[6:, 2]
            indices = np.unique(np.searchsorted(trace.points[:, 2], probe, side="right")-1)
        else:
            indices = range(6, len(trace.points))
        for j in indices:
            if j < 6:
                continue
            batch.append((i, j))
            if len(batch) == batch_size:
                yield pack(batch)
                batch.clear()
    if batch:
        yield pack(batch)


def training_data(traces):
    xs, masks, labels = [], [], []
    for ids, js, x, mask, _ in batches(traces, sample=True):
        y = [traces[i].label if traces[i].points[j, 2] >= -.4 else REJECT
             for i, j in zip(ids, js)]
        # Idle runs are longer than homing runs. Keep extra weight on actual
        # recorded click windows after adding the full negative history.
        extra = [k for k, i in enumerate(ids) if traces[i].recorded and y[k] != REJECT][::2]
        rows = np.concatenate((np.arange(len(ids)), np.asarray(extra, dtype=int)))
        xs.append(x[rows])
        masks.append(mask[rows])
        labels.extend(np.asarray(y)[rows])
    return np.concatenate(xs), np.concatenate(masks), np.array(labels)


def forward(x, mask, model):
    w, b, head, reject = model
    z = x.reshape(-1, N) @ w + b
    np.maximum(z, 0, out=z)
    score = np.empty((len(x), REJECT+1), dtype=np.float32)
    score[:, :-1] = (z @ head).reshape(mask.shape)
    score[:, :-1][~mask] = -np.inf
    score[:, -1] = reject[0]
    score -= score.max(axis=1, keepdims=True)
    np.exp(score, out=score)
    score /= score.sum(axis=1, keepdims=True)
    return z, score


def fit(data, epochs, seed=4611):
    """Adam on masked per-trajectory softmax cross-entropy, including NO_CLICK."""
    x, mask, y = data
    rng = np.random.default_rng(seed)
    model = [rng.normal(0, math.sqrt(2/N), (N, H)).astype("f"), np.zeros(H, "f"),
             rng.normal(0, .18, H).astype("f"), np.array([2.], "f")]
    m = [np.zeros_like(p) for p in model]
    s = [np.zeros_like(p) for p in model]
    step = 0
    for epoch in range(epochs):
        loss = 0.
        lr = .003*(.15+.85*math.cos(math.pi*epoch/(2*epochs))**2)
        order = rng.permutation(len(y))
        for start in range(0, len(y), 256):
            row = order[start:start+256]
            inp = x[row]
            hidden, prob = forward(inp, mask[row], model)
            target = np.arange(len(row)), y[row]
            loss -= np.log(np.maximum(prob[target], 1e-12)).sum()
            prob[target] -= 1
            prob /= len(row)
            delta = prob[:, :-1].reshape(-1)
            dz = delta[:, None]*model[2]
            dz[hidden <= 0] = 0
            grad = (inp.reshape(-1, N).T @ dz, dz.sum(axis=0),
                    hidden.T @ delta, prob[:, -1:].sum(axis=0))
            step += 1
            for param, g, avg, var in zip(model, grad, m, s):
                avg *= .9
                avg += .1*g
                var *= .999
                var += .001*g*g
                param -= lr*((avg/(1-.9**step))/(np.sqrt(var/(1-.999**step))+1e-8) + .0002*param)
        if epoch == 0 or (epoch+1) % 5 == 0 or epoch+1 == epochs:
            print(f"epoch {epoch+1:2d}  training cross-entropy {loss/len(y):.4f}", flush=True)
    return model


def swift_constants(model, source):
    lines = ["    // BEGIN TRAINED PREHEAT WEIGHTS", f"    // {source}"]
    for name, a in zip(("inputWeights", "hiddenBias", "outputWeights", "noClickBias"), model):
        lines.append(f"    static let {name}: [Float] = [")
        for i in range(0, a.size, 8):
            lines.append("        " + ", ".join(f"{z:.9g}" for z in a.flat[i:i+8]) + ",")
        lines.append("    ]")
    lines.append("    // END TRAINED PREHEAT WEIGHTS")
    return "\n".join(lines)


def export(model, source):
    text = SWIFT.read_text()
    block = r"    // BEGIN TRAINED PREHEAT WEIGHTS.*?    // END TRAINED PREHEAT WEIGHTS"
    replacement, count = re.subn(block, swift_constants(model, source), text, flags=re.DOTALL)
    if count != 1:
        raise ValueError(f"Expected exactly one weight block in {SWIFT}")
    SWIFT.write_text(replacement)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--synthetic-only", action="store_true")
    parser.add_argument("--write-swift", action="store_true", help="replace only the delimited Swift weight block")
    parser.add_argument("--epochs", type=int, default=20)
    parser.add_argument("--count", type=int, default=8400, help="number of synthetic trajectories")
    args = parser.parse_args()
    if args.epochs < 1 or args.count < 7:
        parser.error("Use positive epochs and at least seven synthetic trajectories")
    traces = list(synthetic(9131, args.count))
    if not args.synthetic_only:
        traces.extend(balabit(TRAIN, 3721))
    real = len(traces)-args.count
    source = f"{args.count} synthetic trajectories"
    if real:
        source += f" + {real} Balabit movements on synthetic rectangles ({REVISION[:10]})"
    source += f", {args.epochs} epochs."
    data = training_data(traces)
    print("Recorded clicks / idle:", sum(t.recorded and t.kind == "click" for t in traces),
          "/", sum(t.recorded and t.kind == "idle" for t in traces))
    print(f"{source} {len(data[2])} windows, {(data[2] == REJECT).sum()} NO_CLICK.", flush=True)
    model = fit(data, args.epochs)
    if not all(np.isfinite(a).all() for a in model):
        raise ValueError("Non-finite model")
    print(f"{sum(a.size for a in model)} Float32 parameters, {sum(a.nbytes for a in model)} bytes")
    if args.write_swift:
        export(model, source)
        print(f"Wrote {SWIFT}")
    else:
        print(swift_constants(model, source))


if __name__ == "__main__":
    main()
