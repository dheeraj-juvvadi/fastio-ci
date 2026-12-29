#!/usr/bin/env python3
"""Replay the literal Swift weights on held-out, timestamped movements.

A correct prediction is an exact target ID. Rejections count against recall.
Precision includes wrong targets and all fires on negatives. At each horizon
we sample the active warm after processing only earlier events, including
the 0.72/0.35 hysteresis. Missing history counts as NO_CLICK. Separately report
first admissions and whether a negative triggered ANY warm, however briefly.
No click labels or endpoint geometry enter the kinematics.
"""
from __future__ import annotations

import argparse
import re
import sys
sys.dont_write_bytecode = True
from train_preheat import (ENTER, EXIT, H, HORIZONS, N, REJECT, SCROLL, SWIFT, TEST,
                           Trace, balabit, batches, forward, minimum_jerk, np, synthetic)


def load_model():
    text = SWIFT.read_text().split("// BEGIN TRAINED PREHEAT WEIGHTS")[1]
    text = text.split("// END TRAINED PREHEAT WEIGHTS")[0]
    print("Baked model:", text.splitlines()[1].strip("/ "))
    model = []
    for name, shape in zip(("inputWeights", "hiddenBias", "outputWeights", "noClickBias"),
                           ((N, H), (H,), (H,), (1,))):
        array = re.search(rf"static let {name}: \[Float\] = \[([^\]]+)\]", text)
        a = np.array([float(v) for v in array[1].split(",") if v.strip()], dtype="f")
        if not np.isfinite(a).all():
            raise ValueError(f"Bad coefficient in {name}")
        model.append(a.reshape(shape))
    return model


def replay(traces, model):
    # Each tuple is (sample time, active target). Rejections are explicit.
    events = [[] for _ in traces]
    pending = {}
    for ids, js, x, mask, gate in batches(traces):
        _, prob = forward(x, mask, model)
        best = np.argmax(prob[:, :-1], axis=1)
        for k, (i, j) in enumerate(zip(ids, js)):
            trace = traces[i]
            t = trace.points[j, 2]
            active = events[i][-1][1] if events[i] else REJECT
            candidate = int(best[k]) if gate[k] and prob[k, best[k]] >= ENTER else REJECT
            if trace.since_scroll(t) < SCROLL:
                active = REJECT
            elif candidate != REJECT and pending.get(i) == candidate:
                active = candidate
            elif active != REJECT and prob[k, active] < EXIT:
                active = REJECT
            pending[i] = candidate
            events[i].append((t, active))
    return events


def pct(n, d):
    return f"{100*n/d:6.2f}%" if d else "    n/a"


def metrics(pred, label):
    positive = label != REJECT
    fired = pred != REJECT
    ok = fired & (pred == label)
    return (f"precision {pct(ok.sum(), fired.sum())}  recall {pct(ok.sum(), positive.sum())}  "
            f"negative fires {pct((fired & ~positive).sum(), (~positive).sum())}  "
            f"({ok.sum()}/{fired.sum()} correct, {positive.sum()} clicks)")


def summarize(name, traces, events):
    label = np.array([trace.label for trace in traces])
    print(f"\n{name}: {len(traces)} trajectories")
    first = np.full(len(label), REJECT)
    horizons = np.full((len(HORIZONS), len(label)), REJECT)
    click_lead, entry_lead, admissions = [], [], []
    for i, (trace, decisions) in enumerate(zip(traces, events)):
        prev = REJECT
        for t, target in decisions:
            if target != prev and target != REJECT:
                admissions.append(target == trace.label)
                if first[i] == REJECT:
                    first[i] = target
                    if target == trace.label:
                        click_lead.append(-t*1000)
                        rect = trace.rects[target]
                        inside = np.all(abs(trace.points[:, :2]-rect[:2]) <= rect[2:]/2, axis=1)
                        if np.any(inside):
                            # Negative = the pointer had already crossed the boundary.
                            entry_lead.append((trace.points[np.argmax(inside), 2]-t)*1000)
            prev = target
        for j, ms in enumerate(HORIZONS):
            horizons[j, i] = next((y for t, y in reversed(decisions) if t <= -ms/1000), REJECT)
    for ms, pred in zip(HORIZONS, horizons):
        print(f"  -{ms} ms  {metrics(pred, label)}")
    print("  first    " + metrics(first, label))
    print(f"  all admissions {sum(admissions)}/{len(admissions)} correct "
          f"({pct(sum(admissions), len(admissions))})")
    if click_lead:
        print(f"  correct first predictions: mean {np.mean(click_lead):.1f} ms before click "
              f"(median {np.median(click_lead):.1f}), {len(click_lead)} hits")
    if entry_lead:
        print(f"  mean {np.mean(entry_lead):.1f} ms before first observed rect entry "
              f"(median {np.median(entry_lead):.1f}, n={len(entry_lead)})")
    kinds = np.array([trace.kind for trace in traces])
    for kind in sorted(set(kinds)-{"click"}):
        rows = kinds == kind
        false = np.count_nonzero(first[rows] != REJECT)
        print(f"  {kind:8} any fire {false}/{rows.sum()} ({pct(false, rows.sum())})")
    for layout in ("grid", "rail", "rows", "mixed"):
        rows = np.array([trace.layout == layout for trace in traces])
        if np.any(rows):
            print(f"  {layout:6} -150 ms  {metrics(horizons[2, rows], label[rows])}")


def controlled_trials(indices, shifted, end_frame):
    """Same 5×4 grid and deterministic 60 Hz reach as PreheatPredictorTests."""
    r = np.array([[(i % 5)*160+76, (i//5)*232+112, 152, 224] for i in range(20)])
    frame = np.arange(end_frame+1)
    t = frame/60
    u = t/.6
    progress = minimum_jerk(u)**(1.8 if shifted else 1.)
    for i in indices:
        angle = i*2.39996323
        delta = np.array([np.cos(angle), np.sin(angle)]) * (285+(i % 20)*11)
        p = r[12, :2]+(1-progress[:, None])*delta
        if shifted:
            phase = frame*2.2+i*.49
            noise = .60*np.sin(np.pi*u)
            p += noise[:, None]*np.column_stack((np.sin(phase), np.cos(phase)))
        yield Trace(np.column_stack((p, t-.6)), r, 12, "click", "grid")


def personalize(model, traces):
    """Replay the bounded head updates. Only this diagnostic adapts weights.
    All headline metrics below use the frozen shipped weights.
    """
    learned = [param.copy() for param in model]
    offset = np.zeros_like(model[2])
    bias = 0.

    def update(example, actual):
        nonlocal offset, bias
        h, expected, reject = example
        gradient = (h[actual] if actual != REJECT else 0)-expected
        offset = .995*offset + .025*gradient/max(1, np.linalg.norm(gradient))
        offset *= min(1., .30/max(1e-8, np.linalg.norm(offset)))
        bias = np.clip(.995*bias + .025*(int(actual == REJECT)-reject), -.45, .45)
        learned[2] = model[2]+offset
        learned[3] = model[3]+bias

    previous = None
    for ids, js, x, mask, gate in batches(traces):
        for k, (i, j) in enumerate(zip(ids, js)):
            if previous != i:
                active, example, previous, pending = REJECT, None, i, REJECT
            if gate[k] or active != REJECT:
                h, probs = forward(x[k:k+1], mask[k:k+1], learned)
                prob = probs[0]
                best = np.argmax(prob[:-1])
                candidate = best if gate[k] and prob[best] >= ENTER else REJECT
                admit = candidate != REJECT and pending == candidate
                pending = candidate
                if active != REJECT and (prob[active] < EXIT or (admit and best != active)):
                    update(example, REJECT)
                    active, example = REJECT, None
                if active == REJECT and gate[k]:
                    example = h, prob[:-1] @ h, prob[-1]
                    if admit:
                        active = best
            else:
                pending = REJECT
            if j == len(traces[i].points)-1 and example is not None:
                update(example, traces[i].label)
    return learned


def regression(model):
    def hits(traces, weights):
        return sum(events[-1][1] == trace.label for events, trace in zip(replay(traces, weights), traces))

    normal = list(controlled_trials(range(100), False, 27))
    adapted = personalize(model, list(controlled_trials(range(50), True, 33)))
    shifted = list(controlled_trials(range(50, 150), True, 27))
    before = hits(shifted, model)
    after = hits(shifted, adapted)
    correct = hits(normal, model)
    print(f"Controlled center-card trials at -150 ms: {correct}/100. "
          f"Shifted curve: {before}/100 → {after}/100 after 50 separate clicks.")
    _, _, x, mask, _ = next(batches(normal[:1]))
    _, probabilities = forward(x, mask, model)
    print(f"Swift fixture, frame 27: p(card-12)={probabilities[-1, 12]:.7f}, "
          f"p(NO_CLICK)={probabilities[-1, REJECT]:.7f}")
    if correct <= 90 or after <= before+10:
        print("Controlled trajectory regression", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--synthetic-only", action="store_true", help="skip Balabit (no downloads)")
    parser.add_argument("--validation", action="store_true", help="use development split instead of test")
    parser.add_argument("--count", type=int, default=2800)
    args = parser.parse_args()
    model = load_model()
    regression(model)
    if args.count < 7:
        parser.error("Use at least seven synthetic trajectories")
    print("Validation split" if args.validation else "Held-out test split")
    traces = list(synthetic(3268 if args.validation else 28617, args.count))
    summarize("Synthetic Fitts/minimum-jerk + negatives", traces, replay(traces, model))
    if not args.synthetic_only:
        sessions = ("7/3826583375", "20/3767642011", "23/0405064924", "21/7767882493") if args.validation else TEST
        traces = list(balabit(sessions, 2586 if args.validation else 20845))
        summarize("Balabit RDP replay with simulated Fastio rectangles", traces, replay(traces, model))


if __name__ == "__main__":
    main()
