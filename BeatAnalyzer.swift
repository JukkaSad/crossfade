import Foundation

/// Real-time-safe onset extractor + off-line (main thread) tempo estimator.
/// feed() is called from the audio thread with raw stereo samples; estimate() from the main thread.
final class BeatAnalyzer {
    let sr: Float
    let hop: Int
    let novRate: Float                       // novelty samples per second (~400)
    static let cap = 8192                    // ~20 s of history
    let ring = UnsafeMutablePointer<Float>.allocate(capacity: BeatAnalyzer.cap)
    var count = 0                            // total novelty samples written
    private var lp: Float = 0
    private let alpha: Float
    private var accL: Float = 0, accH: Float = 0
    private var n = 0
    private var prevL: Float = 0, prevH: Float = 0
    private(set) var level: Float = 0        // recent signal energy (for silence detection)

    init(sampleRate: Float) {
        sr = sampleRate
        hop = max(1, Int(sampleRate / 400))
        novRate = sampleRate / Float(hop)
        alpha = 1 - expf(-2 * Float.pi * 150 / sampleRate)
        for i in 0..<BeatAnalyzer.cap { ring[i] = 0 }
    }

    deinit { ring.deallocate() }

    /// Audio-thread safe: no allocation, no locks.
    @inline(__always) func feed(_ l: Float, _ r: Float) {
        let x = (l + r) * 0.5
        lp += alpha * (x - lp)
        let hi = x - lp
        accL += lp * lp; accH += hi * hi; n += 1
        if n == hop {
            let eL = logf(1 + 1000 * accL / Float(hop)), eH = logf(1 + 1000 * accH / Float(hop))
            let nov = max(0, eL - prevL) + max(0, eH - prevH)
            ring[count % BeatAnalyzer.cap] = nov
            count += 1
            level = 0.9 * level + 0.1 * (accL + accH) / Float(hop)
            prevL = eL; prevH = eH; accL = 0; accH = 0; n = 0
        }
    }

    /// Returns (bpm, confidence) or nil if there is too little / too quiet material.
    func estimate(minBPM: Float = 70, maxBPM: Float = 180) -> (bpm: Float, conf: Float)? {
        let total = count
        let m = min(total, 6400)             // last 16 s
        guard m >= Int(novRate * 6), level > 1e-7 else { return nil }
        var x = [Float](repeating: 0, count: m)
        var mean: Float = 0
        for i in 0..<m { x[i] = ring[(total - m + i) % BeatAnalyzer.cap]; mean += x[i] }
        mean /= Float(m)
        var energy: Float = 0
        for i in 0..<m { x[i] = max(0, x[i] - mean); energy += x[i] * x[i] }
        guard energy > 1e-6 else { return nil }

        let lagMin = Int(novRate * 60 / maxBPM), lagMax = Int(novRate * 60 / minBPM)
        // autocorrelation up to 4*lagMax so we can use harmonic (comb) scoring
        let maxLag = min(lagMax * 4 + 2, m / 2)
        var ac = [Float](repeating: 0, count: maxLag + 1)
        for lag in lagMin...maxLag {
            var s: Float = 0
            let cnt = m - lag
            x.withUnsafeBufferPointer { p in
                for i in 0..<cnt { s += p[i] * p[i + lag] }
            }
            ac[lag] = s / Float(cnt)
        }
        var best = -Float.infinity, bestLag = lagMin
        var sum: Float = 0, cntScores = 0
        var score = [Float](repeating: 0, count: lagMax + 2)
        for lag in lagMin...lagMax {
            var s = ac[lag]
            if lag * 2 <= maxLag { s += 0.5 * ac[lag * 2] }
            if lag * 4 <= maxLag { s += 0.25 * ac[lag * 4] }
            let bpm = 60 * novRate / Float(lag)
            let lg = log2f(bpm / 120) / 0.8     // mild preference for typical dance/pop tempi
            s *= expf(-0.5 * lg * lg)
            score[lag] = s
            sum += s; cntScores += 1
            if s > best { best = s; bestLag = lag }
        }
        // parabolic interpolation around the peak (on the raw autocorrelation)
        var refined = Float(bestLag)
        if bestLag > lagMin && bestLag < lagMax {
            let a = ac[bestLag - 1], b = ac[bestLag], c = ac[bestLag + 1]
            let d = a - 2 * b + c
            if d < 0 { refined += 0.5 * (a - c) / d }
        }
        let mu = sum / Float(max(cntScores, 1))
        guard best > 0, mu > 0 else { return nil }
        return (60 * novRate / refined, best / mu)
    }
}
