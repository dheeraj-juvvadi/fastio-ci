import Foundation

private enum PreheatWeights {
    // BEGIN TRAINED PREHEAT WEIGHTS
    // 8400 synthetic trajectories + 2856 Balabit movements on synthetic rectangles (d00d6f7792), 20 epochs.
    static let inputWeights: [Float] = [
        -0.0945407227, -0.299648881, -0.358651698, -1.22216237, -0.62873739, 0.978215933, 0.927266121, 0.305530488,
        0.450433105, 0.392614573, -0.471240282, 0.580478966, -0.177628919, -0.24883087, 0.446792394, -0.175358966,
        -0.0563480519, 0.453176886, -0.243445843, 0.0502829663, -0.0316779725, 0.0573946796, 0.0177358724, -0.0390837081,
        0.622097015, 0.135420889, -0.12745294, -0.399383307, -0.161297098, -0.214722306, 0.785988331, 0.344115108,
        0.113210134, 0.159639791, -0.0817717239, 0.856181026, 0.03906646, 1.09824407, 0.225695103, 0.772004843,
        -0.13747704, -0.198489726, 0.937882006, 0.509043992, -0.268260568, -0.744147897, 0.386061579, -0.739907146,
        -1.57115698, 0.0565773249, -0.666091025, -1.19388247, -0.485194355, 1.32669449, -0.660315156, -0.481109947,
        0.572460771, 0.168333933, 0.0163881276, -0.7579844, 0.00106231798, 0.0628433675, 0.0833901167, -0.315376014,
        -0.071835123, -0.327132285, -0.55546385, 0.26222232, -0.991500974, -0.681808829, -0.707737327, 0.140327483,
        -0.215363398, -0.0272197574, 0.398983359, 0.22302182, 0.287084073, -0.385846168, -0.302445918, -0.0388527326,
        0.134293154, -0.698148549, 0.318519711, 0.312269837, 0.191387415, 0.0844466835, 0.0293351784, 0.728594244,
        0.0346206836, 0.0533198006, 0.0577926338, 0.105152547, -0.15420647, -0.219640151, -0.207047388, -0.940808773,
        0.202603474, -0.541235983, 0.382119566, -1.04135633, 1.29272556, 0.104677208, -0.782227874, -0.231049433,
        1.43498933, 0.759526014, 0.435129106, -0.0579755828, -1.4231174, -0.995454788, 0.938803673, 0.63665843,
        1.26250625, -0.0335276499, -0.239268675, 0.162642628, -1.3917377, -0.959044099, -0.129323408, -0.472668201,
        -0.527010977, -0.919705331, 0.556562066, -1.26983154, 0.616172493, -0.774312973, -0.215278789, 0.0310856123,
        -0.970179558, -1.60374403, 0.735367417, -0.154856458, -0.309422523, 0.0132497381, 2.19084692, -0.22496362,
        -0.692511261, 0.185831964, 0.344291538, -0.0458044112, -1.39771485, 0.445632488, -0.586663187, 0.210873887,
        -0.00572658563, -0.657198668, -0.106236272, 0.798254907, -0.241426587, 0.308786571, 0.312141001, 1.95123768,
        -4.03739357, 0.458902538, 0.912475646, 0.291267991, 1.76055121, -0.675225496, 0.205136701, 0.0900430009,
        -1.82229078, 1.02675545, 0.0497671589, 0.187822729, 0.349959731, -0.295635968, -0.0189201869, 0.0906167105,
        1.5310123, -0.0150131993, 0.920896471, 0.589913607, -1.96166837, 0.459747493, 0.789618373, -0.75665164,
        -2.04841113, 0.792216837, -1.01351011, 0.431556791, 1.23778248, 1.19701815, -0.126184747, -0.49915722,
        1.6084888, 0.0712317377, 0.441762894, 0.743429959, 1.15353906, 0.208355621, 1.64931476, -0.427558839,
        -0.346583635, -0.241674289, -0.427343667, 0.372259587, 0.185440078, 0.0663698688, -1.28597093, -0.150379822,
        -0.232433751, -0.432372808, 0.727610826, -0.209430635, -0.577241063, 0.40744409, -0.363366514, -0.136627659,
        -0.289731592, -0.282270789, -2.03910661, 0.53649509, 0.363803893, -0.12626116, -0.28987819, -0.366906017,
        -0.0443857536, -0.630031526, 0.196124539, -0.177094683, 0.319276035, -0.128626004, 0.499914199, 0.713993132,
        0.0288221836, 0.496415108, 0.401748568, -1.03433824, 0.251630008, 0.20085986, 0.278428465, 0.673371613,
        0.191899568, -0.332527667, 0.500195444, 0.671345532, -0.167735636, -0.210235134, -0.114571407, -0.222919717,
        0.0133451652, 0.0195930172, -0.529792607, 0.57052964, -0.0161022991, -0.0479493216, -0.00967767276, 0.0258052126,
        -0.198834613, -0.160580635, 0.52354908, 0.216207832, -0.0688181967, -1.01700592, -0.80173558, -1.25771379,
        -0.0227873437, 0.0575956516, -0.185849041, 0.373759985, 0.89307189, -0.14059861, -0.0319544151, 0.0544136949,
        0.204513058, -0.573575377, 0.369555563, -0.0159844533, 0.0519342907, -0.060462933, 0.47559762, 0.0881527737,
        0.16181919, 0.13476415, 0.0485870354, 0.322489053, 0.072221078, 0.883439362, 0.365969688, 0.177232906,
        0.0216995534, 0.0106494743, 0.0320984721, 0.420056164, -0.402460545, -0.913204253, 0.188245818, -0.0551021993,
        0.720533133, 0.0456479825, 0.406952351, 0.903824866, -1.74139214, -0.148876563, -0.377147555, 0.791929007,
        -0.918511391, -0.0362139866, 0.691019118, 0.018023219, 0.864042342, 0.314152807, 1.46083248, -0.929287434,
        -2.35052633, 1.30102301, 0.184617341, -0.234801158, 0.195600078, -0.222085297, 0.263972878, -0.130445644,
        -0.165190279, -0.565664649, -0.526179254, 0.879693747, -0.353446215, -0.654318571, -0.0205899756, -1.08619225,
        1.38086736, -0.456994295, -1.52369845, -0.0349519476, -0.868065476, -0.540014625, -0.486429006, 0.00311390986,
        -0.130084515, -0.753902078, -0.628104627, 0.764532745, 1.35005367, -0.337474763, -0.466297954, 0.294951677,
    ]
    static let hiddenBias: [Float] = [
        0.00747865858, -0.231130302, -0.331482768, 0.34491235, 0.57166636, 0.324871689, -0.395361871, 0.0781937838,
        0.240700603, 0.305938751, 0.601634085, 0.0696636885, -0.965524435, -0.00015104175, -0.528307319, 0.329063565,
        -0.372240692, 0.416798681, 0.209835678, 0.256571651, 0.135191873, -0.0755548552, 0.214509085, -0.0720709339,
    ]
    static let outputWeights: [Float] = [
        -0.835841715, 0.0880522728, 0.247843146, 0.892927527, -3.16756868, -0.558800757, -0.239325121, -0.73210907,
        1.75942767, -0.735721231, -1.16276574, -0.177189216, 1.1241523, -0.568949521, 1.07964885, -0.549629569,
        -4.32598543, -0.645345867, -1.73815584, 0.55356276, 0.876396656, -0.0366823226, -0.771383405, -0.32798925,
    ]
    static let noClickBias: [Float] = [
        1.80307579,
    ]
    // END TRAINED PREHEAT WEIGHTS
}

/// Rectangles and pointer samples must share one coordinate space. The shell
/// uses window points, with the original monotonic NSEvent timestamp in seconds.
struct PreheatTarget: Equatable, Sendable {
    let id: String
    let rect: CGRect

    fileprivate var valid: Bool {
        !rect.isEmpty && rect.width.isFinite && rect.height.isFinite &&
            rect.midX.isFinite && rect.midY.isFinite
    }

    /// Registration order isn't z-order. Neither a dwell nor a click can
    /// disambiguate two controls covering the same window point.
    static func uniqueIndex(at point: CGPoint, in targets: [Self]) -> Int? {
        var match: Int?
        for i in targets.indices where targets[i].valid && targets[i].rect.contains(point) {
            guard match == nil else { return nil }
            match = i
        }
        return match
    }
}

struct PreheatPrediction: Equatable, Sendable {
    let id: String
    let confidence: Float
    let startedAt: TimeInterval
}

struct PreheatStats: Equatable, Sendable {
    fileprivate(set) var hits = 0
    fileprivate(set) var misses = 0
    fileprivate(set) var cancelledFalseStarts = 0
    fileprivate(set) var averageLeadMs = 0.0
    var accuracy: Double { Double(hits) / Double(max(1, hits + misses)) }
}

private typealias XY = SIMD2<Double>

@inline(__always) private func dot(_ a: XY, _ b: XY) -> Double { a.x * b.x + a.y * b.y }
@inline(__always) private func length(_ p: XY) -> Double { dot(p, p).squareRoot() }

/// Inline storage, including when a decision retains its history for feedback.
/// Ages larger than count repeat the oldest point, as in train_preheat.py.
private struct PreheatSamples {
    private var x = SIMD16<Double>(repeating: 0)
    private var y = SIMD16<Double>(repeating: 0)
    private var t = SIMD16<Double>(repeating: 0)
    private var head = 0
    private(set) var count = 0

    mutating func append(_ point: CGPoint, at time: TimeInterval) {
        head = (head + 1) & 15
        x[head] = point.x
        y[head] = point.y
        t[head] = time
        count = min(count + 1, 16)
    }

    private func index(_ age: Int) -> Int { (head - min(age, count - 1)) & 15 }
    func time(_ age: Int) -> Double { t[index(age)] }
    func point(_ age: Int) -> XY {
        let i = index(age)
        return XY(x[i], y[i])
    }
    func velocity(_ age: Int, span: Int) -> XY {
        (point(age) - point(age + span)) / max(1e-6, time(age) - time(age + span))
    }
}

/// Compute common kinematics once, even on a full page of shelves.
private struct PreheatMotion {
    let samples: PreheatSamples
    let point: XY
    let unit: XY
    let speed: Double
    let stop: XY
    let ratio: Double
    let acceleration: Double
    let turns: Double
    let roughness: Double
    let scrollAge: Double
    var braking: Bool { ratio < 0.965 && acceleration < 0 && speed > 1e-6 }

    init(_ samples: PreheatSamples, sinceScroll: TimeInterval) {
        self.samples = samples
        point = samples.point(0)
        let v = samples.velocity(0, span: 3)
        speed = length(v)
        unit = v / max(1e-6, speed)
        var peak = max(1e-6, speed)
        for age in 1...12 { peak = max(peak, length(samples.velocity(age, span: 3))) }
        ratio = speed / peak
        let previous = samples.velocity(3, span: 3)
        let a = (speed - dot(previous, unit)) * 2 / (samples.time(0) - samples.time(6))
        acceleration = min(2, max(-2, 0.1 * a / peak))
        // Correct for the half-chord delay of the measured velocity before
        // applying v² / (2 |a|). Cap projections at 400 ms of travel.
        let now = max(0, speed + min(0, a) * (samples.time(0) - samples.time(3)) * 0.5)
        stop = point + unit * min(0.4 * now, now * now / (2 * max(-a, 1e-6)))

        var last = XY.zero
        var similarity = 0.0
        for age in 0..<5 {
            let delta = samples.point(age) - samples.point(age + 1)
            let direction = delta / max(1e-6, length(delta))
            if age > 0 { similarity += dot(last, direction) }
            last = direction
        }
        turns = min(3, 6 * sqrt(max(0, 2 * (1 - 0.25 * similarity))))
        let dv = samples.velocity(0, span: 2) - 2 * samples.velocity(2, span: 2)
        let jerk = dv + samples.velocity(4, span: 2)
        roughness = min(3, 3 * sqrt(length(jerk) / peak))
        scrollAge = min(1, max(0, sinceScroll))
    }
}

private struct PreheatGeometry {
    let size: XY
    let center: XY
    let distance: Double
    let diagonal: Double
    let stopOffset: XY
    let angle: Double
    let error: Double
    var cost: Double { error + 0.15 * (1 - angle) }

    init(_ rect: CGRect, _ motion: PreheatMotion) {
        size = XY(max(1, rect.width), max(1, rect.height))
        center = XY(rect.midX, rect.midY)
        let q = center - motion.point
        distance = length(q)
        diagonal = length(size)
        let u = motion.unit
        let width = abs(u.y) * size.x + abs(u.x) * size.y
        let miss = abs(q.y * u.x - q.x * u.y) / max(width, 1e-6)
        angle = dot(q, u) / max(distance, 1e-6) - min(3, miss)
        stopOffset = center - motion.stop
        let outside = XY(max(0, abs(stopOffset.x) - size.x / 2), max(0, abs(stopOffset.y) - size.y / 2))
        error = length(outside) / diagonal + 0.35 * length(stopOffset / size)
    }

    /// The order, units and feature combinations are shared with features()
    /// in scripts/preheat/train_preheat.py. The last two SIMD lanes are unused.
    func features(_ m: PreheatMotion, margin: Double) -> SIMD16<Float> {
        let q = center - m.point
        let edge = length(XY(max(0, abs(q.x) - size.x / 2), max(0, abs(q.y) - size.y / 2)))
        let extent = max(1e-6, abs(q.x) * size.x + abs(q.y) * size.y)
        var approach = 0.0, dwell = 0.0, previous = 0.0
        for age in 0..<6 {
            let delta = center - m.samples.point(age)
            let squared = dot(delta, delta)
            if age > 0 && squared > previous { approach += 1 }
            if abs(delta.x) <= size.x / 2 && abs(delta.y) <= size.y / 2 { dwell += 1 }
            previous = squared
        }
        let across = abs(m.unit.x) * abs(stopOffset.y) / size.y + abs(m.unit.y) * abs(stopOffset.x) / size.x
        var f = SIMD16<Float>(repeating: 0)
        f[0] = Float(min(4, (distance + edge) * 0.5 / diagonal))
        f[1] = Float(min(5, log2(1 + distance * distance / extent)))
        f[2] = Float(angle)
        f[3] = Float(min(4, error))
        f[4] = Float(m.ratio)
        f[5] = Float(m.acceleration)
        f[6] = Float(m.turns)
        f[7] = Float(min(8, max(1, ceil(20 * distance / max(m.speed, 1e-6)))) / 8)
        f[8] = edge == 0 ? Float(1 + dwell / 6 * max(-m.acceleration, 0)) : 0
        f[9] = Float(approach / 5)
        f[10] = Float(min(2, max(-2, margin)))
        f[11] = Float(min(3, across))
        f[12] = Float(m.roughness)
        f[13] = Float(m.scrollAge)
        return f
    }
}

private struct PreheatFrame {
    let motion: PreheatMotion
    let first: Double
    let second: Double

    init(motion: PreheatMotion, targets: [PreheatTarget]) {
        self.motion = motion
        var best = Double.infinity, runnerUp = Double.infinity
        for target in targets where target.valid {
            let cost = PreheatGeometry(target.rect, motion).cost
            if cost < best { runnerUp = best; best = cost }
            else if cost < runnerUp { runnerUp = cost }
        }
        first = best
        second = runnerUp
    }

    func hidden(_ target: PreheatTarget) -> PreheatHidden {
        let g = PreheatGeometry(target.rect, motion)
        let margin = second.isFinite ? (g.cost == first ? second : first) - g.cost : 0
        return PreheatHidden.activate(g.features(motion, margin: margin))
    }
}

/// The weight table is row-major [14, 24]. Load three unaligned vectors from
/// each row of the literal Float array, without allocating per target.
private struct PreheatHidden {
    typealias Vector = SIMD8<Float>
    var a = Vector.zero
    var b = Vector.zero
    var c = Vector.zero

    static func load(_ bytes: UnsafeRawBufferPointer, row: Int = 0) -> Self {
        let start = 24 * row * MemoryLayout<Float>.stride
        return Self(a: bytes.loadUnaligned(fromByteOffset: start, as: Vector.self),
                    b: bytes.loadUnaligned(fromByteOffset: start + 32, as: Vector.self),
                    c: bytes.loadUnaligned(fromByteOffset: start + 64, as: Vector.self))
    }

    static let bias = PreheatWeights.hiddenBias.withUnsafeBytes { load($0) }
    static let initialHead = PreheatWeights.outputWeights.withUnsafeBytes { load($0) }

    static func activate(_ input: SIMD16<Float>) -> Self {
        var z = bias
        PreheatWeights.inputWeights.withUnsafeBytes { bytes in
            for i in 0..<14 { z.add(load(bytes, row: i), times: input[i]) }
        }
        z.a.replace(with: Vector.zero, where: z.a .< Vector.zero)
        z.b.replace(with: Vector.zero, where: z.b .< Vector.zero)
        z.c.replace(with: Vector.zero, where: z.c .< Vector.zero)
        return z
    }

    mutating func add(_ other: Self, times factor: Float) {
        a += other.a * factor
        b += other.b * factor
        c += other.c * factor
    }

    mutating func scale(_ factor: Float) {
        a *= factor
        b *= factor
        c *= factor
    }

    func product(_ other: Self) -> Float {
        let terms = a * other.a + b * other.b + c * other.c
        return terms.sum()
    }
}

/// One instance per window. It retains one decision for a single supervised
/// update. No event history, identifiers or personalized weights leave memory.
final class PreheatPredictor {
    static let enter: Float = 0.72
    static let leave: Float = 0.35
    static let scrollQuietPeriod: TimeInterval = 0.250
    static let maxGap: TimeInterval = 0.180

    private struct Observation {
        let frame: PreheatFrame
        let expected: PreheatHidden
        let reject: Float
    }
    private var samples = PreheatSamples()
    private var lastScroll = -Double.infinity
    private var observation: Observation?
    private var pendingID: String?
    private var countedMiss = false
    private var adjustment = PreheatHidden()
    private var head = PreheatHidden.initialHead
    private var rejectOffset: Float = 0
    private(set) var prediction: PreheatPrediction?
    private(set) var stats = PreheatStats()
    private(set) var noClickProbability: Float = 1

    var adaptationNorm: Float { sqrt(adjustment.product(adjustment) + rejectOffset * rejectOffset) }
    var quietUntil: TimeInterval { lastScroll + Self.scrollQuietPeriod }
    func isSuppressed(at time: TimeInterval) -> Bool { time < quietUntil }

    func scroll(at time: TimeInterval) {
        guard time.isFinite else { return }
        lastScroll = max(time, lastScroll)
        reset()
    }

    /// Navigation and scrolling revoke a decision without labelling the user's
    /// motion as a negative example. Neither event tells us where they'd click.
    func reset() {
        if prediction != nil { stats.cancelledFalseStarts += 1 }
        clearHistory()
    }

    private func clearHistory() {
        samples = PreheatSamples()
        pendingID = nil
        countedMiss = false
        observation = nil
        prediction = nil
        noClickProbability = 1
    }

    /// nil is NO_CLICK. An existing warm can survive a momentary confidence
    /// dip, but can never be transferred to a neighbor below the entry gate.
    @discardableResult
    func move(to point: CGPoint, at time: TimeInterval, targets: [PreheatTarget],
              holdingPoster: String? = nil) -> PreheatPrediction? {
        guard time.isFinite, point.x.isFinite, point.y.isFinite else { reset(); return nil }
        guard !isSuppressed(at: time) else { return nil }
        if samples.count > 0 {
            let dt = time - samples.time(0)
            if dt <= 0 { return prediction }
            if dt > Self.maxGap {
                if let holdingPoster, prediction?.id == holdingPoster { clearHistory() }
                else { reset() }
            }
        }
        samples.append(point, at: time)
        guard !targets.isEmpty else { reset(); return nil }
        guard samples.count >= 7 else { return nil }
        let motion = PreheatMotion(samples, sinceScroll: time - lastScroll)
        guard motion.braking || prediction != nil else {
            pendingID = nil
            noClickProbability = 1
            return nil
        }

        let frame = PreheatFrame(motion: motion, targets: targets)
        let reject = PreheatWeights.noClickBias[0] + rejectOffset
        var maxScore = reject, sum: Float = 1
        var expected = PreheatHidden()
        var best = -Float.infinity, previous = -Float.infinity
        var bestID: String?
        // Streaming log-sum-exp, including the no-click class. Retain the
        // expectation for d(log p)/d(head), not all candidates' activations.
        for target in targets where target.valid {
            let hidden = frame.hidden(target)
            let score = head.product(hidden)
            if score > best { best = score; bestID = target.id }
            if target.id == prediction?.id { previous = score }
            if score > maxScore {
                let scale = exp(maxScore - score)
                sum *= scale
                expected.scale(scale)
                maxScore = score
            }
            let weight = exp(score - maxScore)
            sum += weight
            expected.add(hidden, times: weight)
        }
        guard let bestID, sum.isFinite else { reset(); return nil }
        expected.scale(1 / sum)
        noClickProbability = exp(reject - maxScore) / sum
        let confidence = exp(best - maxScore) / sum
        let retained = exp(previous - maxScore) / sum
        // An isolated braking spike over a neighbor is common during browsing.
        // Confirm on a second distinct event before admitting either tier.
        let candidate = motion.braking && confidence >= Self.enter ? bestID : nil
        let admit = candidate != nil && pendingID == candidate
        pendingID = candidate
        if let old = prediction {
            if retained >= Self.leave && (!admit || bestID == old.id) {
                prediction = PreheatPrediction(id: old.id, confidence: retained, startedAt: old.startedAt)
                return prediction
            }
            // Losing the braking signal on arrival isn't a negative example
            // while the same poster still owns its read. The motion model
            // can abstain without inventing a confidence for a stationary user.
            if old.id == holdingPoster && !admit { prediction = nil }
            else { recordMiss(predictedID: old.id) }
        }
        if motion.braking {
            observation = Observation(frame: frame, expected: expected, reject: noClickProbability)
            if admit {
                countedMiss = false
                prediction = PreheatPrediction(id: bestID, confidence: confidence, startedAt: time)
            }
        }
        return prediction
    }

    /// A clock-free replay uses the model's admission as the start of work.
    func recordClick(at point: CGPoint, targets: [PreheatTarget], time: TimeInterval? = nil) {
        guard samples.count > 0 else { return }
        let clicked = PreheatTarget.uniqueIndex(at: point, in: targets).map { targets[$0] }
        let start = clicked?.id == prediction?.id ? prediction?.startedAt : nil
        recordClick(on: clicked, time: time ?? samples.time(0), matchedReadAt: start, attempted: prediction != nil)
    }

    /// The live window supplies the actual start of the matching read. A
    /// prediction alone (or a queued task) cannot earn a hit or lead time.
    func recordClick(on clicked: PreheatTarget?, time: TimeInterval, matchedReadAt: TimeInterval?,
                     attempted: Bool, awaitingDwell: Bool = false) {
        defer { clearHistory() }
        guard time.isFinite, attempted || ((samples.count > 0 || awaitingDwell) && clicked != nil) else { return }
        if let start = matchedReadAt, clicked != nil, start <= time {
            stats.hits += 1
            let lead = (time - start) * 1000
            stats.averageLeadMs += (lead - stats.averageLeadMs) / Double(stats.hits)
        } else if attempted || !countedMiss {
            // A veer already charged to this reach must not be counted again
            // on mouse-down unless another target was actually admitted.
            stats.misses += 1
        }
        if let observation { learn(observation, actual: clicked) }
    }

    /// A source prediction can pass the model gate before passing the stricter
    /// button gate. Keep the samples, but don't charge a rejected admission.
    func declinePrediction() {
        prediction = nil
    }

    func recordMiss(predictedID: String) {
        guard prediction?.id == predictedID, let observation else { return }
        recordAbandonedRead()
        learn(observation, actual: nil)
        if pendingID == predictedID { pendingID = nil }
        prediction = nil
        self.observation = nil
    }

    func recordAbandonedRead() {
        stats.misses += 1
        stats.cancelledFalseStarts += 1
        countedMiss = true
    }

    /// One projected, regularized gradient step on the linear head and reject
    /// bias. Bounds apply to the total displacement from the shipped model.
    private func learn(_ example: Observation, actual: PreheatTarget?) {
        var delta = actual.map { example.frame.hidden($0) } ?? PreheatHidden()
        delta.add(example.expected, times: -1)
        let rate: Float = 0.025 / max(1, sqrt(delta.product(delta)))
        adjustment.scale(0.995)
        adjustment.add(delta, times: rate)
        let norm = sqrt(adjustment.product(adjustment))
        if norm > 0.30 { adjustment.scale(0.30 / norm) }
        head = .initialHead
        head.add(adjustment, times: 1)
        let biasStep: Float = 0.025 * ((actual == nil ? 1 : 0) - example.reject)
        rejectOffset = max(-0.45, min(0.45, 0.995 * rejectOffset + biasStep))
    }
}
