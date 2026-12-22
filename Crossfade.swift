import SwiftUI
import CoreAudio
import AppKit

// MARK: - Core Audio helpers

func getProp<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, as: T.Type, default d: T) -> T {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v = d
    var size = UInt32(MemoryLayout<T>.size)
    AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &v)
    return v
}

func audioProcesses() -> [(obj: AudioObjectID, pid: pid_t, bundleID: String)] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    return ids.map { id in
        let pid: pid_t = getProp(id, kAudioProcessPropertyPID, as: pid_t.self, default: -1)
        let b: CFString = getProp(id, kAudioProcessPropertyBundleID, as: CFString.self, default: "" as CFString)
        return (id, pid, b as String)
    }
}

typealias RespFn = @convention(c) (pid_t) -> pid_t
let respFn: RespFn? = {
    guard let sym = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(sym, to: RespFn.self)
}()
func responsiblePID(_ pid: pid_t) -> pid_t { respFn?(pid) ?? pid }

func defaultOutputUID() -> String? {
    let dev: AudioObjectID = getProp(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, as: AudioObjectID.self, default: 0)
    let uid: CFString = getProp(dev, kAudioDevicePropertyDeviceUID, as: CFString.self, default: "" as CFString)
    let s = uid as String; return s.isEmpty ? nil : s
}

struct OutDevice: Hashable { let uid: String; let name: String }

/// Our own private aggregate is visible to this process; its UID prefix keeps it out of the device list.
let aggregateUIDPrefix = "local.poc.mixer.aggregate."

/// The connected device with this UID, or nil.
func deviceID(forUID uid: String) -> AudioObjectID? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cf = uid as CFString
    var dev = AudioObjectID(0)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let st = withUnsafeMutablePointer(to: &cf) {
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &dev)
    }
    guard st == noErr, dev != 0 else { return nil }
    return dev
}

/// Nominal sample rate of the output device with this UID, or nil if it is not connected.
func sampleRate(ofDevice uid: String) -> Float64? {
    deviceID(forUID: uid).map { getProp($0, kAudioDevicePropertyNominalSampleRate, as: Float64.self, default: 0) }
}

/// Number of output streams, i.e. how many IOProc output buffers the device occupies in an aggregate.
func outputStreamCount(ofDevice uid: String) -> Int {
    guard let dev = deviceID(forUID: uid) else { return 1 }
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr else { return 1 }
    return max(1, Int(size) / MemoryLayout<AudioStreamID>.size)
}

/// Core Audio process objects that belong to the app `bid` right now.
func processObjects(of bid: String) -> [AudioObjectID] {
    let appPIDs = Set(NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == bid }.map { $0.processIdentifier })
    return audioProcesses().filter {
        $0.bundleID == bid || $0.bundleID.hasPrefix(bid + ".") ||
        appPIDs.contains($0.pid) || appPIDs.contains(responsiblePID($0.pid))
    }.map { $0.obj }
}

func outputDevices() -> [OutDevice] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    var result: [OutDevice] = []
    for id in ids {
        var ca = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var sz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &ca, 0, nil, &sz) == noErr, sz > 0 else { continue }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &ca, 0, nil, &sz, raw) == noErr else { continue }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        guard list.reduce(0, { $0 + Int($1.mNumberChannels) }) > 0 else { continue }
        let uid: CFString = getProp(id, kAudioDevicePropertyDeviceUID, as: CFString.self, default: "" as CFString)
        let name: CFString = getProp(id, kAudioObjectPropertyName, as: CFString.self, default: "" as CFString)
        if (uid as String).isEmpty || (uid as String).hasPrefix(aggregateUIDPrefix) { continue }
        result.append(OutDevice(uid: uid as String, name: name as String))
    }
    return result
}

// MARK: - Engine

/// Shared parameter block (UI thread writes, audio thread reads).
/// 0 gain1, 1 gain2, 2 crossfade(0=deck1..1=deck2), 3 filter(-1 LP..+1 HP), 4 echoMix, 5 echoTime(s),
/// 6 echoFeedback, 7 master, 8/9 cue deck1/2 (monitor), 10 monitor volume, 12/13 tempo-sync playback rate target deck1/2, 14 mute main output (monitor unaffected)
final class Shared {
    static let count = 16
    static let defaults: [Float] = [1, 1, 0.5, 0, 0, 0.35, 0.35, 1, 0, 1, 1, 0, 1, 1, 0, 0]
    let p = UnsafeMutablePointer<Float>.allocate(capacity: Shared.count)
    // diagnostics: 0 callbacks, 1 inBufs, 2 outBufs, 3 mainBytes, 4 peakA, 5 peakB, 6 mainPeak, 7 monPeak
    let d = UnsafeMutablePointer<Float>.allocate(capacity: 8)
    init() {
        for i in 0..<Shared.count { p[i] = Shared.defaults[i] }
        for i in 0..<8 { d[i] = 0 }
    }
}

/// Real-time DSP.
///   main    = (deck1*g1*xfadeGain1 + deck2*g2*xfadeGain2) -> DJ filter -> echo -> master
///   monitor = cued decks (pre-fader, no FX) if any cue is on, otherwise a copy of main; times monitor volume
final class DSP {
    let sr: Float
    let maxDelay: Int
    let buf: [UnsafeMutablePointer<Float>]
    let z = UnsafeMutablePointer<Float>.allocate(capacity: 4)   // biquad state: z1L z1R z2L z2R
    var w = 0
    var gA: Float = 1, gB: Float = 1, gM: Float = 1, gMon: Float = 1, gMute: Float = 1
    var cA: Float = 0, cB: Float = 0, cAny: Float = 0
    var dly: Float
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var lastF: Float = 99
    var filterOn = false

    // Beat sync: per-deck delay line read at a variable rate (varispeed). Deck audio runs `syncLag` s behind live.
    let syncOn: Bool
    static let syncLag: Double = 2.0
    let ringLen: Int
    let rings: [UnsafeMutablePointer<Float>]            // interleaved stereo
    let rpos = UnsafeMutablePointer<Double>.allocate(capacity: 2)
    let rs = UnsafeMutablePointer<Double>.allocate(capacity: 2)  // smoothed playback rate; Float would stall short of target
    static let minLag: Double = 0.5, lagHeadroom: Double = 1.5   // a tempo offset stops at these distances from the ring's ends
    private(set) var limitedDecks = 0                             // bit k: deck k can't hold its sync rate any longer
    var wp = 0
    let analyzers: [BeatAnalyzer]

    init(sampleRate: Float, sync: Bool) {
        sr = sampleRate
        syncOn = sync
        ringLen = Int(sampleRate * 8)
        rings = (0..<2).map { _ in
            let b = UnsafeMutablePointer<Float>.allocate(capacity: Int(sampleRate * 8) * 2)
            b.initialize(repeating: 0, count: Int(sampleRate * 8) * 2); return b
        }
        analyzers = [BeatAnalyzer(sampleRate: sampleRate), BeatAnalyzer(sampleRate: sampleRate)]
        for k in 0..<2 { rpos[k] = -DSP.syncLag * Double(sampleRate); rs[k] = 1 }
        maxDelay = Int(sampleRate * 2)
        buf = (0..<2).map { _ in
            let b = UnsafeMutablePointer<Float>.allocate(capacity: Int(sampleRate * 2))
            b.initialize(repeating: 0, count: Int(sampleRate * 2)); return b
        }
        for i in 0..<4 { z[i] = 0 }
        dly = 0.35 * sampleRate
    }

    deinit {
        z.deallocate(); rpos.deallocate(); rs.deallocate()
        for b in buf { b.deallocate() }
        for r in rings { r.deallocate() }
    }

    func updateFilter(_ f: Float) {
        lastF = f
        if abs(f) < 0.02 { filterOn = false; return }
        filterOn = true
        let hp = f > 0
        let fc: Float = hp ? 20 * powf(10, 2.6 * f) : 20000 * powf(10, 2 * f)
        let w0 = 2 * Float.pi * min(fc, sr * 0.45) / sr
        let c = cosf(w0), alpha = sinf(w0) / (2 * 0.9)
        let a0 = 1 + alpha
        if hp { b0 = (1 + c) / 2; b1 = -(1 + c); b2 = (1 + c) / 2 }
        else  { b0 = (1 - c) / 2; b1 = 1 - c;    b2 = (1 - c) / 2 }
        a1 = -2 * c; a2 = 1 - alpha
        b0 /= a0; b1 /= a0; b2 /= a0; a1 /= a0; a2 /= a0
    }

    /// Inputs are interleaved stereo from the taps. Outputs are interleaved with `chM` / `chN` channels.
    func run(main: UnsafeMutablePointer<Float>, nMain: Int, chM: Int,
             mon: UnsafeMutablePointer<Float>?, nMon: Int, chN: Int,
             inA: UnsafePointer<Float>?, nA: Int, inB: UnsafePointer<Float>?, nB: Int,
             p: UnsafeMutablePointer<Float>, dg: UnsafeMutablePointer<Float>) {
        for i in 0..<nMain { main[i] = 0 }
        if let mon = mon { for i in 0..<nMon { mon[i] = 0 } }
        let frames = min(nMain / max(chM, 1), mon == nil ? Int.max : nMon / max(chN, 1))
        let xf = p[2]
        let tA = p[0] * min(1, 2 * (1 - xf)), tB = p[1] * min(1, 2 * xf), tM = p[7]
        let tCA: Float = p[8] > 0.5 ? 1 : 0, tCB: Float = p[9] > 0.5 ? 1 : 0
        let tAny: Float = (tCA > 0 || tCB > 0) ? 1 : 0
        let tMon = p[10]
        let tMute: Float = p[14] > 0.5 ? 0 : 1
        if p[3] != lastF { updateFilter(p[3]) }
        let mixAmt = p[4], fb = min(p[6], 0.92)
        let tdly = min(max(p[5] * sr, 64), Float(maxDelay - 2))
        var pkA: Float = 0, pkB: Float = 0, pkM: Float = 0, pkN: Float = 0
        let md = Float(maxDelay)
        for fr in 0..<frames {
            gA += (tA - gA) * 0.002; gB += (tB - gB) * 0.002; gM += (tM - gM) * 0.002; gMon += (tMon - gMon) * 0.002; gMute += (tMute - gMute) * 0.002
            cA += (tCA - cA) * 0.002; cB += (tCB - cB) * 0.002; cAny += (tAny - cAny) * 0.002
            dly += (tdly - dly) * 0.0005
            var rp = Float(w) - dly; if rp < 0 { rp += md }
            let ri = min(Int(rp), maxDelay - 1), frac = rp - Float(ri)
            let ri2 = ri + 1 == maxDelay ? 0 : ri + 1
            // raw tap samples for this frame -> beat analyzers, then (optionally) the varispeed delay line
            var smp = (Float(0), Float(0), Float(0), Float(0))   // a.L a.R b.L b.R
            if let ia = inA, fr * 2 + 1 < nA { smp.0 = ia[fr * 2]; smp.1 = ia[fr * 2 + 1] }
            if let ib = inB, fr * 2 + 1 < nB { smp.2 = ib[fr * 2]; smp.3 = ib[fr * 2 + 1] }
            analyzers[0].feed(smp.0, smp.1); analyzers[1].feed(smp.2, smp.3)
            if syncOn {
                let wi = wp % ringLen
                rings[0][wi * 2] = smp.0; rings[0][wi * 2 + 1] = smp.1
                rings[1][wi * 2] = smp.2; rings[1][wi * 2 + 1] = smp.3
                for k in 0..<2 {
                    var lag = Double(wp) - rpos[k]
                    if lag < 0.05 * Double(sr) || lag > Double(ringLen) - 0.5 * Double(sr) {
                        rpos[k] = Double(wp) - DSP.syncLag * Double(sr); lag = DSP.syncLag * Double(sr)
                    }
                    let rt = p[12 + k]
                    var r = rt
                    if abs(rt - 1) < 0.0005 {      // not syncing: drift back to the nominal lag
                        let err = Float(lag / Double(sr) - DSP.syncLag)
                        r = 1 + max(-0.03, min(0.03, 0.25 * err))
                        limitedDecks &= ~(1 << k)
                    } else if (rt > 1 && lag < DSP.minLag * Double(sr)) || (rt < 1 && lag > Double(ringLen) - DSP.lagHeadroom * Double(sr)) {
                        r = 1                       // out of delay line: give up the tempo match instead of jumping
                        limitedDecks |= 1 << k
                    } else {
                        limitedDecks &= ~(1 << k)
                    }
                    rs[k] += (Double(r) - rs[k]) * 0.00003
                    rpos[k] += rs[k]
                    let i0 = Int(rpos[k]), fr0 = Float(rpos[k] - Double(i0))
                    let j0 = ((i0 % ringLen) + ringLen) % ringLen, j1 = (j0 + 1) % ringLen
                    let rg = rings[k]
                    let l = rg[j0 * 2] + (rg[j1 * 2] - rg[j0 * 2]) * fr0
                    let rr = rg[j0 * 2 + 1] + (rg[j1 * 2 + 1] - rg[j0 * 2 + 1]) * fr0
                    if k == 0 { smp.0 = l; smp.1 = rr } else { smp.2 = l; smp.3 = rr }
                }
                wp += 1
            }
            for c in 0..<2 {
                let a = c == 0 ? smp.0 : smp.1, b = c == 0 ? smp.2 : smp.3
                pkA = max(pkA, abs(a)); pkB = max(pkB, abs(b))
                var x = a * gA + b * gB
                if filterOn {
                    let y = b0 * x + z[c]
                    z[c] = b1 * x - a1 * y + z[2 + c]
                    z[2 + c] = b2 * x - a2 * y
                    x = y
                }
                let bf = buf[c]
                let del = bf[ri] + (bf[ri2] - bf[ri]) * frac
                bf[w] = x + del * fb
                x += del * mixAmt
                let mainV = max(-1, min(1, x * gM))
                // mono outputs get the average of L and R (the buffers were zeroed above)
                let mv = mainV * gMute      // mute affects the main output only
                if chM == 1 { main[fr] += 0.5 * mv } else if c < chM { main[fr * chM + c] = mv }
                pkM = max(pkM, abs(mv))
                if let mon = mon {
                    let cue = a * cA + b * cB
                    let v = max(-1, min(1, (mainV * (1 - cAny) + cue * cAny) * gMon))
                    if chN == 1 { mon[fr] += 0.5 * v } else if c < chN { mon[fr * chN + c] = v }
                    pkN = max(pkN, abs(v))
                }
            }
            w += 1; if w == maxDelay { w = 0 }
        }
        dg[4] = pkA; dg[5] = pkB; dg[6] = pkM; dg[7] = pkN
    }
}

struct EngineError: Error, LocalizedError { let msg: String; var errorDescription: String? { msg } }

final class MixEngine {
    var taps: [(id: AudioObjectID, bundleID: String, desc: CATapDescription)] = []
    // What the running engine was built against; all nil when stopped.
    private(set) var outUID: String?
    private(set) var monUID: String?
    private var outRate: Float64?
    private var monRate: Float64?
    var aggregate: AudioObjectID = 0
    var procID: AudioDeviceIOProcID?
    let shared = Shared()
    let queue = DispatchQueue(label: "mixer.io", qos: .userInteractive)

    /// mainUID / monitorUID: empty main = system default; empty monitor = no monitor output.
    var dsp: DSP?

    private func resolve(mainUID: String, monitorUID: String) -> (out: String, mon: String?)? {
        guard let out = mainUID.isEmpty ? defaultOutputUID() : mainUID else { return nil }
        // A disconnected monitor is left out, so the main mix keeps playing without it.
        let usable = !monitorUID.isEmpty && monitorUID != out && sampleRate(ofDevice: monitorUID) != nil
        return (out, usable ? monitorUID : nil)
    }

    /// True if the devices or their sample rates no longer match what the running engine was built against.
    func needsRebuild(mainUID: String, monitorUID: String) -> Bool {
        guard let now = resolve(mainUID: mainUID, monitorUID: monitorUID) else { return true }
        return now.out != outUID || now.mon != monUID
            || sampleRate(ofDevice: now.out) != outRate || now.mon.flatMap({ sampleRate(ofDevice: $0) }) != monRate
    }

    /// Point the live taps at the apps' current audio processes. Returns false if Core Audio rejects the change.
    func updateTaps() -> Bool {
        for t in taps {
            let objs = processObjects(of: t.bundleID)
            if Set(objs) == Set(t.desc.processes) { continue }
            let old = t.desc.processes
            t.desc.processes = objs
            var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var ref = t.desc
            let st = withUnsafeMutablePointer(to: &ref) {
                AudioObjectSetPropertyData(t.id, &addr, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
            }
            if st != noErr { t.desc.processes = old; return false }
        }
        return true
    }

    /// `requireAudio`: fail if an app has no audio process. Off when rebuilding, where the app may be restarting.
    func start(bundleIDs: [String], mainUID: String, monitorUID: String, beatSync: Bool, requireAudio: Bool = true) throws {
        guard let (outUID, monUID) = resolve(mainUID: mainUID, monitorUID: monitorUID) else { throw EngineError(msg: "No default output device") }
        var tapList: [[String: Any]] = []
        for bid in bundleIDs {
            let objs = processObjects(of: bid)
            if objs.isEmpty && requireAudio { stop(); throw EngineError(msg: "\(bid) has no audio process yet. Start playback in it, then try again.") }
            let desc = CATapDescription(stereoMixdownOfProcesses: objs)
            desc.uuid = UUID()
            desc.muteBehavior = .mutedWhenTapped   // mute the original only while we are reading it
            desc.isPrivate = true
            var tap = AudioObjectID(0)
            let st = AudioHardwareCreateProcessTap(desc, &tap)
            if st != noErr { stop(); throw EngineError(msg: "CreateProcessTap failed (\(st)) for \(bid)") }
            taps.append((tap, bid, desc))
            // No drift compensation: it resamples each tap against an estimated clock rate, and an idle tap (no audio
            // from that deck) gives a wandering estimate that shows up as pitch fluctuation on the other deck.
            tapList.append([kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: false])
        }
        var subs: [[String: Any]] = [[kAudioSubDeviceUIDKey: outUID]]
        if let m = monUID { subs.append([kAudioSubDeviceUIDKey: m, kAudioSubDeviceDriftCompensationKey: true]) }
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Crossfade",
            kAudioAggregateDeviceUIDKey: aggregateUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: subs,
            kAudioAggregateDeviceTapListKey: tapList,
        ]
        var st = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &aggregate)
        if st != noErr { stop(); throw EngineError(msg: "CreateAggregateDevice failed (\(st))") }

        let rate: Float64 = getProp(aggregate, kAudioDevicePropertyNominalSampleRate, as: Float64.self, default: 48000)
        let dsp = DSP(sampleRate: Float(rate > 8000 ? rate : 48000), sync: beatSync)
        self.dsp = dsp
        let p = shared.p, dg = shared.d
        let hasMon = monUID != nil
        let monIndex = outputStreamCount(ofDevice: outUID)     // monitor buffers follow all of the main device's
        st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, queue) { _, inData, _, outData, _ in
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            let outs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: outData))
            dg[0] += 1; dg[1] = Float(ins.count); dg[2] = Float(outs.count)
            guard let om = outs.first, let main = om.mData?.assumingMemoryBound(to: Float.self) else { return }
            dg[3] = Float(om.mDataByteSize)
            var mon: UnsafeMutablePointer<Float>? = nil, nMon = 0, chN = 2
            if hasMon, outs.count > monIndex, let mb = outs[monIndex].mData {
                mon = mb.assumingMemoryBound(to: Float.self)
                nMon = Int(outs[monIndex].mDataByteSize) / 4; chN = max(1, Int(outs[monIndex].mNumberChannels))
            }
            // tap streams are the last 2 input buffers (earlier ones would be the devices' own inputs)
            func src(_ k: Int) -> (UnsafePointer<Float>?, Int) {
                let i = ins.count - 2 + k
                guard i >= 0, i < ins.count, let m = ins[i].mData else { return (nil, 0) }
                return (UnsafePointer(m.assumingMemoryBound(to: Float.self)), Int(ins[i].mDataByteSize) / 4)
            }
            let (a, na) = src(0), (b, nb) = src(1)
            dsp.run(main: main, nMain: Int(om.mDataByteSize) / 4, chM: max(1, Int(om.mNumberChannels)),
                    mon: mon, nMon: nMon, chN: chN, inA: a, nA: na, inB: b, nB: nb, p: p, dg: dg)
        }
        if st != noErr { stop(); throw EngineError(msg: "CreateIOProc failed (\(st))") }
        st = AudioDeviceStart(aggregate, procID)
        if st != noErr { stop(); throw EngineError(msg: "DeviceStart failed (\(st))") }
        self.outUID = outUID; self.monUID = monUID
        outRate = sampleRate(ofDevice: outUID)
        monRate = monUID.flatMap { sampleRate(ofDevice: $0) }
    }

    func stop() {
        if aggregate != 0 {
            if let p = procID { AudioDeviceStop(aggregate, p); AudioDeviceDestroyIOProcID(aggregate, p) }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        for t in taps { AudioHardwareDestroyProcessTap(t.id) }
        taps = []; aggregate = 0; procID = nil
        outUID = nil; monUID = nil; outRate = nil; monRate = nil
    }
}

// MARK: - UI

struct AppOption: Hashable { let bundleID: String; let name: String }

enum P { static let mute = 14, xfade = 2, filter = 3, echoMix = 4, echoTime = 5, echoFB = 6, master = 7, cue = 8, monVol = 10 }

@MainActor final class Model: ObservableObject {
    @Published var apps: [AppOption] = []
    @Published var outputs: [OutDevice] = []
    @Published var sel: [String] = ["", ""]
    @Published var mainOut = ""        // "" = system default
    @Published var monitorOut = ""     // "" = none
    @Published var values: [Float] = Shared.defaults {
        didSet {
            for i in values.indices { engine.shared.p[i] = values[i] }
            applyAutoCue()
        }
    }
    /// Auto cue: monitor follows the deck that is NOT dominant on the main output.
    @Published var autoCue = true { didSet { applyAutoCue() } }
    @Published var pinned = true
    @Published var beatSync = false
    @Published var bpm: [Float?] = [nil, nil]       // smoothed tempo of each deck's raw audio
    @Published var syncInfo = ""
    var lastEnd = 0                                  // which deck owned the main output at the last end of the crossfader
    var bpmCandidate: [Float?] = [nil, nil]
    var bpmMisses = [0, 0]
    var tick = 0
    @Published var showDebug = false
    @Published var showFX = false
    @Published var fading = false
    @Published var running = false
    @Published var status = "Pick two apps, start playback in both, press Start."
    @Published var diag = ""
    let fadeDuration = 4.0
    var fadeTimer: Timer?
    var fadeTarget: Float = 1
    let engine = MixEngine()
    var timer: Timer?
    private var pendingSync: DispatchWorkItem?
    private var rebuildFailures = 0
    private var forceRebuild = false

    init() {
        applyAutoCue()
        refresh()
        listenForAudioChanges()
        let poll = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                self.tick += 1
                // Sample rate changes (e.g. a Bluetooth profile switch) are polled; the rest arrives via listeners.
                if self.tick % 4 == 0, self.pendingSync == nil,
                   self.engine.needsRebuild(mainUID: self.mainOut, monitorUID: self.monitorOut) { self.scheduleSync() }
                if self.beatSync {
                    if self.tick % 4 == 0 { self.updateBPM() }
                    self.updateSync()
                }
                guard self.showDebug, self.tick % 2 == 0 else { return }
                let d = self.engine.shared.d
                self.diag = String(format: "callbacks %.0f  inBufs %.0f  outBufs %.0f  mainBytes %.0f\npeak deck1 %.3f  deck2 %.3f  main %.3f  monitor %.3f", d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7])
            }
        }
        RunLoop.main.add(poll, forMode: .common)     // keep firing during slider drags and menus
        timer = poll
    }

    private func listenForAudioChanges() {
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices,
                    kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyServiceRestarted] {
            var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if sel == kAudioHardwarePropertyServiceRestarted {
                        self.forceRebuild = true
                        self.listenForAudioChanges()     // a service restart drops all listeners
                    }
                    // While reconnecting, the backoff timer decides when to try again.
                    if self.rebuildFailures == 0 || self.forceRebuild { self.scheduleSync() }
                }
            }
        }
    }

    /// Coalesces bursts of notifications and gives a new device a moment to settle.
    private func scheduleSync(after delay: Double = 0.3) {
        pendingSync?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.syncAudio() } }
        pendingSync = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func syncAudio() {
        pendingSync = nil
        guard running else { forceRebuild = false; return }
        outputs = outputDevices().sorted { $0.name.lowercased() < $1.name.lowercased() }
        // A chosen main device that vanished is not replaced: don't start playing somewhere unexpected.
        if !mainOut.isEmpty && sampleRate(ofDevice: mainOut) == nil {
            stopEngine()
            refresh()
            status = "Main output disconnected. Stopped; original audio restored."
        } else if forceRebuild || engine.needsRebuild(mainUID: mainOut, monitorUID: monitorOut) || !engine.updateTaps() {
            rebuild()
        }
    }

    private func rebuild() {
        forceRebuild = false
        engine.stop()
        resetSync()
        do {
            try engine.start(bundleIDs: sel, mainUID: mainOut, monitorUID: monitorOut, beatSync: beatSync, requireAudio: false)
            rebuildFailures = 0
            status = runningStatus()
        } catch {
            rebuildFailures += 1
            if rebuildFailures < 4 {
                status = "Audio setup changed; reconnecting…"
                scheduleSync(after: Double(rebuildFailures))
            } else {
                stopEngine()
                status = "Stopped after an audio change: \(error.localizedDescription)"
            }
        }
    }

    private func resetSync() {
        var v = values; v[12] = 1; v[13] = 1; values = v
        bpm = [nil, nil]; bpmMisses = [0, 0]; bpmCandidate = [nil, nil]; syncInfo = ""
    }

    private func stopEngine() {
        pendingSync?.cancel(); pendingSync = nil
        rebuildFailures = 0
        engine.stop(); running = false
        resetSync()
    }

    private func runningStatus() -> String {
        var s = "Running. Source apps are muted; Crossfade plays the main mix" + (engine.monUID == nil ? "." : " and the monitor.")
        if !monitorOut.isEmpty && engine.monUID == nil { s += " Monitor is disconnected or is the main output." }
        return s
    }

    func updateBPM() {
        guard let dsp = engine.dsp else { return }
        var next = bpm
        for k in 0..<2 {
            guard let e = dsp.analyzers[k].estimate(), e.conf > 2.5 else { bpmMisses[k] = 0; continue }
            if let old = bpm[k], abs(e.bpm - old) / old < 0.04 {
                next[k] = old * 0.7 + e.bpm * 0.3; bpmMisses[k] = 0
            } else if bpm[k] == nil {
                next[k] = e.bpm
            } else {                     // a different tempo: accept after 3 consecutive readings that agree
                if let c = bpmCandidate[k], bpmMisses[k] > 0, abs(e.bpm - c) / c < 0.04 { bpmMisses[k] += 1 }
                else { bpmCandidate[k] = e.bpm; bpmMisses[k] = 1 }
                if bpmMisses[k] >= 3 { next[k] = e.bpm; bpmMisses[k] = 0 }
            }
        }
        bpm = next
    }

    /// While the crossfader is between its ends, play the incoming deck at the speed that matches the primary deck's tempo.
    func updateSync() {
        let x = values[P.xfade]
        if x <= 0.02 { lastEnd = 0 } else if x >= 0.98 { lastEnd = 1 }
        var t: [Float] = [1, 1]
        if x > 0.02 && x < 0.98 {
            let inc = 1 - lastEnd
            if let mb = bpm[lastEnd], let ib = bpm[inc] {
                var r = mb / ib
                while r > 1.3 { r /= 2 }
                while r < 0.75 { r *= 2 }
                if abs(r - 1) <= 0.12 {
                    t[inc] = r
                    if let d = engine.dsp, d.limitedDecks & (1 << inc) != 0 {
                        syncInfo = "Sync paused: held too long, \(name(inc)) is at its own speed"
                    } else {
                        syncInfo = String(format: "Sync: %@ → %.1f BPM (%+.1f%%)", name(inc), mb, (r - 1) * 100)
                    }
                } else { syncInfo = "Sync off: tempo gap too large (\(Int(mb)) vs \(Int(ib)) BPM)" }
            } else { syncInfo = "Sync off: BPM not detected yet" }
        } else { syncInfo = "" }
        if values[12] != t[0] || values[13] != t[1] {
            var v = values; v[12] = t[0]; v[13] = t[1]; values = v
        }
    }

    var keyMonitor: Any?
    var muted: Bool { values[P.mute] > 0.5 }
    /// Display name of the app on a deck (decks are identified by their app, not by number).
    func name(_ i: Int) -> String {
        apps.first { $0.bundleID == sel[i] }?.name ?? (sel[i].isEmpty ? "No app" : sel[i])
    }
    func toggleMute() { values[P.mute] = muted ? 0 : 1 }

    /// Space = mute/unmute, Shift+Space = crossfade (while the window is focused).
    func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard e.keyCode == 49, !e.isARepeat,
                  e.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return e }
            MainActor.assumeIsolated {
                guard let self else { return }
                if e.modifierFlags.contains(.shift) { self.autoFade() } else { self.toggleMute() }
            }
            return nil
        }
    }

    var applyingAutoCue = false
    func applyAutoCue() {
        guard autoCue, !applyingAutoCue else { return }
        applyingAutoCue = true
        defer { applyingAutoCue = false }
        let deck1Dominant = values[P.xfade] <= 0.5
        // deck 1 on main (crossfader toward 1) -> cue deck 2, and vice versa
        let want: [Float] = deck1Dominant ? [0, 1] : [1, 0]
        if values[P.cue] != want[0] || values[P.cue + 1] != want[1] {
            var v = values                      // single assignment: one didSet, no partial state
            v[P.cue] = want[0]; v[P.cue + 1] = want[1]
            values = v
        }
    }

    func bind(_ i: Int) -> Binding<Double> {
        Binding(get: { Double(self.values[i]) }, set: { self.values[i] = Float($0) })
    }
    func flag(_ i: Int) -> Binding<Bool> {
        Binding(get: { self.values[i] > 0.5 }, set: { self.values[i] = $0 ? 1 : 0 })
    }

    /// Crossfade slider binding; moving it by hand cancels an auto fade.
    func bindXfade() -> Binding<Double> {
        Binding(get: { Double(self.values[P.xfade]) },
                set: { self.cancelFade(); self.values[P.xfade] = Float($0) })
    }

    func cancelFade() { fadeTimer?.invalidate(); fadeTimer = nil; fading = false }

    /// Fade to whichever side the crossfader is not already closest to. Pressing again mid-fade reverses.
    func autoFade() {
        let from = values[P.xfade]
        let to: Float = fading ? (fadeTarget == 1 ? 0 : 1) : (from < 0.5 ? 1 : 0)
        cancelFade()
        fadeTarget = to; fading = true
        let start = Date()
        let fade = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                let k = min(1, Float(Date().timeIntervalSince(start) / self.fadeDuration))
                self.values[P.xfade] = from + (to - from) * k
                if k >= 1 { self.cancelFade() }
            }
        }
        RunLoop.main.add(fade, forMode: .common)
        fadeTimer = fade
    }

    func resetFX() { for i in [P.filter, P.echoMix, P.echoTime, P.echoFB] { values[i] = Shared.defaults[i] } }

    func refresh() {
        apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
            .map { AppOption(bundleID: $0.bundleIdentifier!, name: $0.localizedName ?? $0.bundleIdentifier!) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        outputs = outputDevices().sorted { $0.name.lowercased() < $1.name.lowercased() }
        for i in 0..<2 where sel[i].isEmpty {
            let want = i == 0 ? "com.google.Chrome" : "com.spotify.client"
            if apps.contains(where: { $0.bundleID == want }) { sel[i] = want }
        }
        if !mainOut.isEmpty && !outputs.contains(where: { $0.uid == mainOut }) { mainOut = "" }
        if !monitorOut.isEmpty && !outputs.contains(where: { $0.uid == monitorOut }) { monitorOut = "" }
    }

    func toggle() {
        if running { stopEngine(); status = "Stopped. Original audio restored."; return }
        guard !sel[0].isEmpty, !sel[1].isEmpty, sel[0] != sel[1] else { status = "Choose two different apps."; return }
        do {
            try engine.start(bundleIDs: sel, mainUID: mainOut, monitorUID: monitorOut, beatSync: beatSync)
            running = true
            rebuildFailures = 0
            bpm = [nil, nil]; bpmMisses = [0, 0]; bpmCandidate = [nil, nil]; syncInfo = ""; lastEnd = values[P.xfade] >= 0.5 ? 1 : 0
            status = runningStatus()
        } catch { status = error.localizedDescription }
    }
}

/// Sets the hosting window's level so it floats above other apps.
struct WindowPin: NSViewRepresentable {
    let pinned: Bool
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            w.level = pinned ? .floating : .normal
            w.collectionBehavior = pinned ? [.canJoinAllSpaces, .fullScreenAuxiliary] : []
        }
    }
}

struct SliderRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let readout: String
    var body: some View {
        HStack {
            Text(label).frame(width: 78, alignment: .leading)
            Slider(value: $value, in: range)
            Text(readout).monospacedDigit().frame(width: 64, alignment: .trailing).foregroundStyle(.secondary)
        }
    }
}

struct BigButtonStyle: ButtonStyle {
    let color: Color
    var filled = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(RoundedRectangle(cornerRadius: 14).fill(filled ? color : color.opacity(0.15)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(color, lineWidth: filled ? 0 : 2))
            .foregroundStyle(filled ? Color.white : color)
            .shadow(color: color.opacity(filled ? 0.45 : 0), radius: configuration.isPressed ? 2 : 7, y: 2)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

struct DeckCard: View {
    @ObservedObject var m: Model
    let i: Int
    let onAir: Bool

    var appName: String { m.apps.first { $0.bundleID == m.sel[i] }?.name ?? "Choose app…" }

    var body: some View {
        VStack(alignment: .leading, spacing: onAir ? 10 : 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(onAir ? "ON AIR" : "NEXT")
                    .font(.caption.bold()).padding(.horizontal, 7).padding(.vertical, 2)
                    .background(onAir ? Color.red : Color.secondary.opacity(0.35), in: Capsule())
                    .foregroundStyle(onAir ? .white : .primary)
                if m.monitorOut != "" && m.values[P.cue + i] > 0.5 { Text("🎧").font(.caption) }
                Spacer()
                if m.running && m.beatSync {
                    Text(m.bpm[i].map { String(format: "%.1f", $0) } ?? "–")
                        .font(.system(size: onAir ? 34 : 18, weight: .semibold, design: .rounded).monospacedDigit())
                    Text("BPM").font(.caption).foregroundStyle(.secondary)
                }
            }
            Menu {
                ForEach(m.apps, id: \.bundleID) { app in Button(app.name) { m.sel[i] = app.bundleID } }
            } label: {
                Text(appName).font(.system(size: onAir ? 30 : 17, weight: .bold)).lineLimit(1)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(m.running)
            HStack {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: m.bind(i), in: 0...1.5)
                Text("\(Int(m.values[i] * 100))%").monospacedDigit().frame(width: 46, alignment: .trailing).foregroundStyle(.secondary)
            }
        }
        .padding(onAir ? 16 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(onAir ? Color.red.opacity(0.10) : Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(onAir ? Color.red.opacity(0.5) : Color.clear, lineWidth: 1.5))
    }
}

struct ContentView: View {
    @ObservedObject var m: Model
    @State private var showSettings = false

    var body: some View {
        let onAir = m.values[P.xfade] <= 0.5 ? 0 : 1
        VStack(alignment: .leading, spacing: 14) {
            DeckCard(m: m, i: onAir, onAir: true)
            DeckCard(m: m, i: 1 - onAir, onAir: false)

            HStack(spacing: 12) {
                let to2 = m.fading ? m.fadeTarget == 1 : m.values[P.xfade] < 0.5
                Button { m.autoFade() } label: {
                    VStack(spacing: 2) {
                        Text(m.fading ? "Reverse fade" : "Crossfade → \(m.name(to2 ? 1 : 0))").font(.system(size: 17, weight: .bold))
                            .lineLimit(1).minimumScaleFactor(0.6)
                        Text("⇧ Space · 4 s").font(.caption).opacity(0.85)
                    }
                }.buttonStyle(BigButtonStyle(color: .blue))
                Button { m.toggleMute() } label: {
                    VStack(spacing: 2) {
                        Text(m.muted ? "Unmute" : "Mute").font(.system(size: 17, weight: .bold))
                        Text(m.muted ? "Main output is silent" : "Space").font(.caption).opacity(0.85)
                    }
                }.buttonStyle(BigButtonStyle(color: m.muted ? .orange : .gray, filled: m.muted))
            }

            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Text(m.name(0)).font(.caption.bold()).lineLimit(1).frame(maxWidth: 90, alignment: .leading)
                    Slider(value: m.bindXfade(), in: 0...1)
                    Text(m.name(1)).font(.caption.bold()).lineLimit(1).frame(maxWidth: 90, alignment: .trailing)
                }
                HStack {
                    Button("Center") { m.cancelFade(); m.values[P.xfade] = 0.5 }.controlSize(.small)
                    Spacer()
                    if !m.syncInfo.isEmpty { Text(m.syncInfo).font(.caption).foregroundStyle(.secondary) }
                }
            }

            HStack {
                Button(m.running ? "Stop" : "Start") { m.toggle() }.keyboardShortcut(.defaultAction).controlSize(.large)
                Text(m.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Toggle("Pin", isOn: $m.pinned).toggleStyle(.switch).controlSize(.small)
            }

            DisclosureGroup("Settings", isExpanded: $showSettings) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Main output").frame(width: 92, alignment: .leading)
                        Picker("", selection: $m.mainOut) {
                            Text("System default").tag("")
                            ForEach(m.outputs, id: \.uid) { Text($0.name).tag($0.uid) }
                        }.labelsHidden().disabled(m.running)
                    }
                    HStack {
                        Text("Monitor").frame(width: 92, alignment: .leading)
                        Picker("", selection: $m.monitorOut) {
                            Text("None").tag("")
                            ForEach(m.outputs, id: \.uid) { Text($0.name).tag($0.uid) }
                        }.labelsHidden().disabled(m.running)
                    }
                    HStack {
                        Text("Monitor vol").frame(width: 92, alignment: .leading)
                        Slider(value: m.bind(P.monVol), in: 0...1.5)
                    }
                    HStack(spacing: 10) {
                        Toggle("Auto cue", isOn: $m.autoCue)
                        if !m.autoCue {
                            Toggle("🎧 \(m.name(0))", isOn: m.flag(P.cue)).toggleStyle(.button)
                            Toggle("🎧 \(m.name(1))", isOn: m.flag(P.cue + 1)).toggleStyle(.button)
                        }
                    }.controlSize(.small)
                    Toggle("Beat sync on crossfade (adds ~2 s latency; set before Start)", isOn: $m.beatSync)
                        .controlSize(.small).disabled(m.running)
                    HStack {
                        Button("Refresh devices & apps") { m.refresh() }.disabled(m.running).controlSize(.small)
                    }

                    DisclosureGroup("Effects (main mix)", isExpanded: $m.showFX) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack { Spacer(); Button("Reset") { m.resetFX() }.controlSize(.small) }
                            let f = m.values[P.filter]
                            SliderRow(label: "Filter", value: m.bind(P.filter), range: -1...1,
                                      readout: abs(f) < 0.02 ? "off" : (f < 0 ? "LP \(Int(-f * 100))%" : "HP \(Int(f * 100))%"))
                            SliderRow(label: "Echo", value: m.bind(P.echoMix), range: 0...1, readout: "\(Int(m.values[P.echoMix] * 100))%")
                            SliderRow(label: "Echo time", value: m.bind(P.echoTime), range: 0.05...1.0, readout: "\(Int(m.values[P.echoTime] * 1000)) ms")
                            SliderRow(label: "Feedback", value: m.bind(P.echoFB), range: 0...0.9, readout: "\(Int(m.values[P.echoFB] * 100))%")
                            SliderRow(label: "Master", value: m.bind(P.master), range: 0...1.5, readout: "\(Int(m.values[P.master] * 100))%")
                        }.padding(.top, 6)
                    }
                    DisclosureGroup("Debug", isExpanded: $m.showDebug) {
                        Text(m.diag).font(.system(size: 10, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(.top, 8)
            }
        }
        .padding(18).frame(width: 420)
        .background(WindowPin(pinned: m.pinned))
        .onAppear { m.installKeys() }
    }
}

/// Closing the window quits, so Crossfade never keeps running without controls.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main struct CrossfadeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject var model = Model()
    // `Window`, not `WindowGroup`: a second window would mean a second engine tapping the same apps.
    var body: some Scene { Window("Crossfade", id: "main") { ContentView(m: model) }.windowResizability(.contentSize) }
}
