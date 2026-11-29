// SoundBlr — softens the apps you pick so their lyrics blur out, and plays them on the speaker you pick.
//
// Built to pass App Store review:
//   • Runs in the App Sandbox with hardened runtime; no private APIs, no dlsym.
//   • Never reads other apps' settings; never talks to other apps.
//   • Audio stays on the Mac. No network code at all.
//
// How it works: one Core Audio process tap (macOS 14.2+) grabs the chosen apps' sound and mutes
// the originals. A private aggregate device (tap + the chosen speaker) runs an IO callback that
// low-passes the sound (so lyrics blur), narrows the stereo image, adds a little reverb, and
// plays the result on that speaker. Everything else on the Mac keeps playing normally.
//
// The app lives in the menu bar. Its whole interface is one popover (SwiftUI, hosted in AppKit),
// plus a welcome window on first launch.

import AppKit
import Carbon.HIToolbox      // only for the global keyboard shortcut (RegisterEventHotKey)
import CoreAudio
import Foundation
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

/// The product's name. It is read from Info.plist, so a rename is a change there and nowhere in this file.
let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "SoundBlr"

/// The menu bar icon: filled while the app is on, an outline while it is off.
let menuSymbolOn = "waveform.circle.fill", menuSymbolOff = "waveform.circle"

/// Earlier apps from the same workshop that capture audio the same way. Where one of them is running,
/// this app leaves it alone and pauses, so no song plays twice. On a Mac that never had them this
/// does nothing.
let earlierApps = ["local.muffle": "Muffle", "local.channels": "Channels", "local.muffleroom": "Muffle Room"]

// MARK: - Logging (inside the sandbox container)

let logURL: URL = {
    let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("\(appName).log")
}()

func log(_ s: String) {
    let line = "\(Date()) \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

// MARK: - DSP

final class DSP {
    // Tunable from the UI (written on the main thread, read on the audio thread; single floats/bools).
    var cutoff: Float = 300          // Hz; everything above this is rolled off
    var reverb: Float = 0.24         // wet amount
    var decay: Float = 0.7           // reverb feedback: how long it rings
    var width: Float = 0.12          // stereo width, 0 = mono, 1 = untouched
    var gain: Float = 1.0            // output volume
    var filterOn = true, reverbOn = true, widthOn = true
    var silenced = false             // output nothing (chosen speaker missing); the apps stay captured
    var bypass = false               // switched off: glide the filter open before the tap is let go
    var sampleRate: Float = 48000
    var inPeak: Float = 0            // loudest input since the last 2-second check
    var outPeak: Float = 0
    var livePeak: Float = 0          // the same, read a few times a second while the popover is open

    private var smoothed: Float = -1
    private var dryMix: Float = 0    // 0 = the processed sound, 1 = the app's own samples, untouched
    // Two cascaded biquads per channel = 24 dB/oct Butterworth low-pass.
    private var co = [Float](repeating: 0, count: 10)      // b0 b1 b2 a1 a2 × 2 stages
    private let z: UnsafeMutablePointer<Float>             // 2 ch × 2 stages × 2 states
    // Small Schroeder reverb (4 damped combs + 2 allpasses), mono.
    private let combLen = [1557, 1617, 1491, 1422]
    private let apLen = [556, 441]
    private let combBuf: [UnsafeMutablePointer<Float>]
    private let apBuf: [UnsafeMutablePointer<Float>]
    private let combIdx: UnsafeMutablePointer<Int>
    private let apIdx: UnsafeMutablePointer<Int>
    private let combLP: UnsafeMutablePointer<Float>

    init() {
        z = .allocate(capacity: 8); z.initialize(repeating: 0, count: 8)
        combBuf = combLen.map { let p = UnsafeMutablePointer<Float>.allocate(capacity: $0); p.initialize(repeating: 0, count: $0); return p }
        apBuf = apLen.map { let p = UnsafeMutablePointer<Float>.allocate(capacity: $0); p.initialize(repeating: 0, count: $0); return p }
        combIdx = .allocate(capacity: 4); combIdx.initialize(repeating: 0, count: 4)
        apIdx = .allocate(capacity: 2); apIdx.initialize(repeating: 0, count: 2)
        combLP = .allocate(capacity: 4); combLP.initialize(repeating: 0, count: 4)
    }

    /// Clears filter and reverb memory so a restart doesn't replay a tail from the last session.
    func reset() {
        z.update(repeating: 0, count: 8)
        for (k, b) in combBuf.enumerated() { b.update(repeating: 0, count: combLen[k]) }
        for (k, b) in apBuf.enumerated() { b.update(repeating: 0, count: apLen[k]) }
        combIdx.update(repeating: 0, count: 4); apIdx.update(repeating: 0, count: 2)
        combLP.update(repeating: 0, count: 4)
        smoothed = -1; dryMix = 0
    }

    private func updateCoefficients(_ hz: Float) {
        let fc = max(20, min(hz, sampleRate * 0.45))
        let w0 = 2 * Float.pi * fc / sampleRate
        let cs = cosf(w0), sn = sinf(w0)
        let qs: [Float] = [0.5412, 1.3066]
        co.withUnsafeMutableBufferPointer { c in
            for s in 0..<2 {
                let alpha = sn / (2 * qs[s])
                let a0 = 1 + alpha
                c[s * 5 + 0] = (1 - cs) / 2 / a0
                c[s * 5 + 1] = (1 - cs) / a0
                c[s * 5 + 2] = (1 - cs) / 2 / a0
                c[s * 5 + 3] = -2 * cs / a0
                c[s * 5 + 4] = (1 - alpha) / a0
            }
        }
    }

    @inline(__always) private func lowpass(_ x: Float, _ ch: Int, _ c: UnsafePointer<Float>) -> Float {
        var v = x
        for s in 0..<2 {
            let k = s * 5, zi = ch * 4 + s * 2
            let y = c[k] * v + z[zi]
            z[zi] = c[k + 1] * v - c[k + 3] * y + z[zi + 1]
            z[zi + 1] = c[k + 2] * v - c[k + 4] * y
            v = y
        }
        return v
    }

    /// Keeps loud passages (Volume above 100%, or a long reverb tail) from clipping harshly:
    /// untouched below 0.7, then eased towards full scale instead of being cut flat.
    @inline(__always) private func limit(_ x: Float) -> Float {
        let a = abs(x)
        if a <= 0.7 { return x }
        let y = 0.7 + 0.3 * tanhf((a - 0.7) / 0.3)
        return x < 0 ? -y : y
    }

    /// Processes `frames` samples. Strides allow interleaved or planar layouts.
    func process(inL: UnsafePointer<Float>, inR: UnsafePointer<Float>, inStride: Int,
                 outL: UnsafeMutablePointer<Float>, outR: UnsafeMutablePointer<Float>, outStride: Int,
                 frames: Int) {
        let target: Float = filterOn && !bypass ? cutoff : 20000
        if smoothed < 0 { smoothed = 18000 }           // a fresh start glides in from clear, not a jump
        smoothed *= powf(target / smoothed, 0.2)       // glide when the slider moves, or on switching on/off
        updateCoefficients(smoothed)

        let width: Float = widthOn ? self.width : 1, wet: Float = reverbOn ? reverb : 0, gain = silenced ? 0 : self.gain
        let feedback = min(0.95, decay), damp: Float = 0.35
        // Every slider at zero (and the filter's glide finished): nothing is left to do to the sound, so
        // the app's own samples go out as they came in. A 10 ms crossfade covers the change either way.
        let clean = target >= 20000 && smoothed > 19900 && wet == 0 && width >= 1
        let dryTarget: Float = clean ? 1 : 0, dryStep = 1 / (0.01 * sampleRate)
        var pin: Float = 0, pout: Float = 0

        co.withUnsafeBufferPointer { cb in
            let c = cb.baseAddress!
            for i in 0..<frames {
                let l = inL[i * inStride], r = inR[i * inStride]
                pin = max(pin, abs(l), abs(r))
                let mid = (l + r) * 0.5, side = (l - r) * 0.5 * width

                var rev: Float = 0
                for k in 0..<4 {
                    let b = combBuf[k], j = combIdx[k]
                    let y = b[j]
                    combLP[k] = y * (1 - damp) + combLP[k] * damp
                    b[j] = mid + combLP[k] * feedback
                    combIdx[k] = j + 1 == combLen[k] ? 0 : j + 1
                    rev += y
                }
                rev *= 0.25
                for k in 0..<2 {
                    let b = apBuf[k], j = apIdx[k]
                    let d = b[j]
                    let y = d - 0.5 * rev
                    b[j] = rev + 0.5 * d
                    apIdx[k] = j + 1 == apLen[k] ? 0 : j + 1
                    rev = y
                }

                var ol = limit(lowpass(mid + side + rev * wet, 0, c) * gain)
                var or = limit(lowpass(mid - side + rev * wet, 1, c) * gain)
                if dryMix != dryTarget { dryMix = dryTarget > dryMix ? min(1, dryMix + dryStep) : max(0, dryMix - dryStep) }
                if dryMix > 0 {
                    // The filter and reverb above keep running unheard, so they are warm when a slider moves.
                    let dl = gain > 1 ? limit(l * gain) : l * gain, dr = gain > 1 ? limit(r * gain) : r * gain
                    ol = dryMix >= 1 ? dl : ol + (dl - ol) * dryMix
                    or = dryMix >= 1 ? dr : or + (dr - or) * dryMix
                }
                outL[i * outStride] = ol
                outR[i * outStride] = or
                pout = max(pout, abs(ol), abs(or))
            }
        }
        for i in 0..<8 where abs(z[i]) < 1e-20 { z[i] = 0 }      // flush denormals when silent
        inPeak = max(inPeak, pin); outPeak = max(outPeak, pout); livePeak = max(livePeak, pin)
    }
}

// MARK: - Core Audio helpers (public API only)

let systemObject = AudioObjectID(kAudioObjectSystemObject)

func getProp<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T,
                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let err = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    return err == noErr ? value : nil
}

func getString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    guard let cf: Unmanaged<CFString> = getProp(obj, sel, Unmanaged.passUnretained("" as CFString)) else { return nil }
    return cf.takeRetainedValue() as String
}

func getIDs(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func defaultOutputDevice() -> AudioObjectID? {
    getProp(systemObject, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
}

struct OutputDevice: Equatable { let id: AudioObjectID; let uid: String; let name: String }

/// Real output devices (speakers, headphones, Bluetooth, AirPlay…). Private aggregates are never listed.
func outputDevices() -> [OutputDevice] {
    getIDs(systemObject, kAudioHardwarePropertyDevices).compactMap { id in
        guard !getIDs(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).isEmpty,
              let uid = getString(id, kAudioDevicePropertyDeviceUID),
              let name = getString(id, kAudioObjectPropertyName) else { return nil }
        return OutputDevice(id: id, uid: uid, name: name)
    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
}

struct AudioApp: Equatable {
    let bundleID: String
    let name: String
    var procs: [AudioObjectID]
    var playing: Bool
}

/// Which running app an audio process belongs to, using only public information:
/// the process's own app, or (for helpers like "com.google.Chrome.helper") the running app whose
/// bundle ID prefixes the helper's. Safari's sound comes from shared WebKit helpers, which are
/// attributed to Safari while it runs (other WebKit apps such as Mail are rarely playing music).
func ownerApp(of proc: AudioObjectID, regular: [String: NSRunningApplication]) -> NSRunningApplication? {
    let me = Bundle.main.bundleIdentifier ?? ""
    if let pid: pid_t = getProp(proc, kAudioProcessPropertyPID, pid_t(0)), pid > 0, pid != getpid(),
       let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular,
       let b = app.bundleIdentifier, b != me {
        return app
    }
    guard let bid = getString(proc, kAudioProcessPropertyBundleID), !bid.isEmpty, bid != me,
          !bid.hasPrefix(me + ".") else { return nil }
    if let app = regular[bid] { return app }
    if let best = regular.keys.filter({ bid.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count }) { return regular[best] }
    if bid.hasPrefix("com.apple.WebKit.") { return regular["com.apple.Safari"] }
    if bid.hasPrefix("org.mozilla.") { return regular["org.mozilla.firefox"] }
    return nil
}

/// Every running app that has an audio connection, with its audio process objects.
func audioApps() -> [String: AudioApp] {
    var regular: [String: NSRunningApplication] = [:]
    for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
        // Our earlier apps re-play other apps' sound; blurring them as well would double it up.
        if let b = a.bundleIdentifier, b != Bundle.main.bundleIdentifier, earlierApps[b] == nil { regular[b] = a }
    }
    var apps: [String: AudioApp] = [:]
    for proc in getIDs(systemObject, kAudioHardwarePropertyProcessObjectList) {
        guard let app = ownerApp(of: proc, regular: regular), let b = app.bundleIdentifier,
              regular[b] != nil else { continue }
        let playing = (getProp(proc, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0
        if apps[b] == nil { apps[b] = AudioApp(bundleID: b, name: app.localizedName ?? b, procs: [], playing: false) }
        apps[b]!.procs.append(proc)
        apps[b]!.playing = apps[b]!.playing || playing
    }
    for k in apps.keys { apps[k]!.procs.sort() }
    return apps
}

// MARK: - Engine: one tap, one filter, one speaker (the app keeps one of these per speaker in use)

final class Engine {
    let dsp = DSP()

    /// One process tap, the private aggregate device that plays it, and its audio callback.
    private final class Rig {
        var tapID = AudioObjectID(kAudioObjectUnknown)
        var aggID = AudioObjectID(kAudioObjectUnknown)
        var procID: AudioDeviceIOProcID?

        func destroy() {
            if aggID != kAudioObjectUnknown {
                if let p = procID { AudioDeviceStop(aggID, p); AudioDeviceDestroyIOProcID(aggID, p) }
                AudioHardwareDestroyAggregateDevice(aggID)
            }
            if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
            procID = nil; aggID = AudioObjectID(kAudioObjectUnknown); tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    /// Which rig's callback may play. A new rig takes its turn on its first callback, so the old one
    /// keeps playing until the new one is really running.
    private final class Turn { var current = 0 }

    private var rig: Rig?
    private var retiring: [Rig] = []
    private let turn = Turn()
    private var generation = 0
    private(set) var running = false
    private(set) var tapped: [AudioObjectID] = []
    private(set) var outputUID = ""

    /// Starts blurring `procs` on `output`. If it is already running (for other apps, or on another
    /// speaker), the new tap is built first and then takes over from the old one, so the apps are
    /// never heard untouched in between. Returns nil on success, or a short reason it couldn't start.
    func start(procs: [AudioObjectID], output: OutputDevice) -> String? {
        guard !procs.isEmpty else { stop(); return "empty" }
        let new = Rig()

        let desc = CATapDescription(stereoMixdownOfProcesses: procs)
        desc.name = appName
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped

        var err = AudioHardwareCreateProcessTap(desc, &new.tapID)
        guard err == noErr else {
            new.tapID = AudioObjectID(kAudioObjectUnknown); log("tap failed \(err)")
            return "Couldn't listen to the apps (error \(err))"
        }

        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: appName,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output.uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        err = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &new.aggID)
        guard err == noErr else {
            new.aggID = AudioObjectID(kAudioObjectUnknown); log("aggregate failed \(err)"); new.destroy()
            return "Couldn't open the speaker (error \(err))"
        }

        dsp.sampleRate = Float(getProp(new.aggID, kAudioDevicePropertyNominalSampleRate, Float64(48000)) ?? 48000)
        if rig == nil { dsp.reset() }       // a cold start; on a hand-over the sound simply carries on

        generation += 1
        let mine = generation, turn = self.turn, dsp = self.dsp
        err = AudioDeviceCreateIOProcIDWithBlock(&new.procID, new.aggID, nil) { _, inData, _, outData, _ in
            let outs = UnsafeMutableAudioBufferListPointer(outData)
            for b in outs { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            if turn.current < mine { turn.current = mine }      // first callback: take over from the old rig
            guard turn.current == mine else { return }          // a newer rig has taken over: stay silent
            let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            guard ins.count > 0, outs.count > 0 else { return }

            // The tap stream is the last input (after any inputs the speaker device itself has).
            let ib = ins[ins.count - 1]
            guard let ip = ib.mData?.assumingMemoryBound(to: Float.self), ib.mNumberChannels > 0 else { return }
            let ich = Int(ib.mNumberChannels)
            let inFrames = Int(ib.mDataByteSize) / (4 * ich)
            let inL = UnsafePointer(ip), inR = ich > 1 ? UnsafePointer(ip + 1) : UnsafePointer(ip)

            let ob = outs[0]
            guard let op = ob.mData?.assumingMemoryBound(to: Float.self), ob.mNumberChannels > 0 else { return }
            let och = Int(ob.mNumberChannels)
            var outR = op, outFrames = Int(ob.mDataByteSize) / (4 * och)
            if och > 1 { outR = op + 1 }
            else if outs.count > 1, let p2 = outs[1].mData?.assumingMemoryBound(to: Float.self) {
                outR = p2; outFrames = min(outFrames, Int(outs[1].mDataByteSize) / 4)   // planar
            }
            dsp.process(inL: inL, inR: inR, inStride: ich, outL: op, outR: outR, outStride: och,
                        frames: min(inFrames, outFrames))
        }
        guard err == noErr else { new.procID = nil; new.destroy(); return "Couldn't start audio (error \(err))" }
        err = AudioDeviceStart(new.aggID, new.procID)
        guard err == noErr else { new.destroy(); return "Couldn't start audio (error \(err))" }

        // The old rig keeps the apps muted, and playing blurred, until the new one has taken its turn.
        if let old = rig {
            retiring.append(old)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                old.destroy()
                self?.retiring.removeAll { $0 === old }
            }
        }
        rig = new
        running = true; tapped = procs; outputUID = output.uid
        log("started: output=\(output.name) rate=\(dsp.sampleRate) procs=\(procs.count)")
        return nil
    }

    /// A speaker can change its sample rate under us (Bluetooth does). Keep the filter maths right.
    func refreshRate() {
        guard let r = rig, let sr = getProp(r.aggID, kAudioDevicePropertyNominalSampleRate, Float64(0)), sr > 0,
              abs(Float(sr) - dsp.sampleRate) > 1 else { return }
        dsp.sampleRate = Float(sr)
        log("sample rate is now \(Int(sr))")
    }

    func stop() {
        rig?.destroy(); rig = nil
        retiring.forEach { $0.destroy() }; retiring = []
        if running { log("stopped") }
        running = false; tapped = []; outputUID = ""
    }
}

// MARK: - Settings

struct Param {
    let key: String, title: String
    let lo: Float, hi: Float
    let log: Bool
    let format: (Float) -> String
    let set: (DSP, Float) -> Void
    var toggle: ((DSP, Bool) -> Void)? = nil

    func value(at t: Float) -> Float { log ? lo * powf(hi / lo, t) : lo + (hi - lo) * t }
    func position(of v: Float) -> Float { log ? logf(v / lo) / logf(hi / lo) : (v - lo) / (hi - lo) }
}

let params: [Param] = [
    // Shown as a percentage: 0% is clear, 100% is the most blurred.
    Param(key: "cutoff", title: "Blur", lo: 8000, hi: 150, log: true,
          format: { String(format: "%.0f%%", logf($0 / 8000) / logf(150 / 8000) * 100) },
          set: { $0.cutoff = $1 }, toggle: { $0.filterOn = $1 }),
    Param(key: "reverb", title: "Reverb", lo: 0, hi: 0.6, log: false,
          format: { String(format: "%.0f%%", $0 / 0.6 * 100) }, set: { $0.reverb = $1 }, toggle: { $0.reverbOn = $1 }),
    Param(key: "decay", title: "Reverb Length", lo: 0.5, hi: 0.93, log: false,
          format: { String(format: "%.0f%%", ($0 - 0.5) / 0.43 * 100) }, set: { $0.decay = $1 }),
    // Shown as how far the stereo is narrowed: 0% is the song's own stereo, 100% is mono. It is still
    // saved as a width (1 = untouched), so presets saved before the slider was turned round sound the same.
    Param(key: "width", title: "Narrow Stereo", lo: 1, hi: 0, log: false,
          format: { String(format: "%.0f%%", (1 - $0) * 100) }, set: { $0.width = $1 }, toggle: { $0.widthOn = $1 }),
    Param(key: "gain", title: "Volume", lo: 0, hi: 1.5, log: false,
          format: { String(format: "%.0f%%", $0 * 100) }, set: { $0.gain = $1 }),
]

/// A saved sound, shown to the user as a preset. Volume isn't part of it, so picking one never
/// makes the music jump louder.
struct Preset: Equatable {
    var name: String
    var values: [Float]     // in `presetKeys` order
}
let presetKeys = ["cutoff", "reverb", "decay", "width"]
/// Every slider at zero: the sound is left alone. For sending an app to another speaker and nothing else.
let cleanPreset = Preset(name: "Clean", values: [8000, 0, 0.5, 1])
/// The presets a new install starts with. All of them can be changed, renamed or deleted.
let builtInPresets = [
    Preset(name: "Soft", values: [600, 0.19, 0.80, 0.45]),
    Preset(name: "Heavy", values: [300, 0.24, 0.70, 0.12]),
    Preset(name: "Airy", values: [1400, 0.50, 0.92, 0.90]),
    cleanPreset,
]
/// Names earlier versions saved, and what those presets are called now.
let oldPresetNames = ["Next room": "Soft", "Party bathroom": "Heavy", "Empty mall": "Airy", "My sound": "My Preset",
                      "Next Room": "Soft", "Party Bathroom": "Heavy", "Empty Mall": "Airy", "My Room": "My Preset"]
let defaultPreset = 1
let defaultGain: Float = 1.1
let defaultApps = ["com.spotify.client", "com.apple.Music"]

// MARK: - UI

/// Briefly opens an unmuted, private tap of all system audio so macOS shows its "System Audio
/// Recording" prompt right after the app has explained why, instead of at some random later moment
/// when a picked app first plays. Nothing is muted and nothing is played.
func primeCapturePermission() {
    let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
    desc.name = "\(appName) permission check"
    desc.uuid = UUID(); desc.isPrivate = true; desc.muteBehavior = .unmuted
    var tap = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { log("permission tap failed"); return }
    guard let out = defaultOutputDevice(), let uid = getString(out, kAudioDevicePropertyDeviceUID) else {
        AudioHardwareDestroyProcessTap(tap); return
    }
    let agg: [String: Any] = [
        kAudioAggregateDeviceNameKey: "\(appName) check", kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString]],
    ]
    var aggID = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID) == noErr else {
        AudioHardwareDestroyProcessTap(tap); return
    }
    var proc: AudioDeviceIOProcID?
    AudioDeviceCreateIOProcIDWithBlock(&proc, aggID, nil) { _, _, _, outData, _ in
        for b in UnsafeMutableAudioBufferListPointer(outData) { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
    }
    if let proc { AudioDeviceStart(aggID, proc) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        if let proc { AudioDeviceStop(aggID, proc); AudioDeviceDestroyIOProcID(aggID, proc) }
        AudioHardwareDestroyAggregateDevice(aggID)
        AudioHardwareDestroyProcessTap(tap)
    }
    log("asked for audio capture permission")
}

/// The Mac's own speakers (or headphone jack), if it has them.
func builtInOutput(_ devices: [OutputDevice]) -> OutputDevice? {
    let builtIn = devices.filter { getProp($0.id, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeBuiltIn }
    // Headphones plugged into the Mac are what the user is listening on, so prefer them.
    return builtIn.first { $0.name.localizedCaseInsensitiveContains("headphone") } ?? builtIn.first
}

func setDefaultOutput(_ id: AudioObjectID) -> Bool {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v = id
    return AudioObjectSetPropertyData(systemObject, &addr, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &v) == noErr
}

/// A problem the user can act on, shown as a card in the popover and at the top of the right-click menu.
struct Notice: Equatable {
    enum Action { case openPrivacy, useBuiltIn, useMac, info }
    let text: String
    let button: String?
    let action: Action
}

/// One app in the list of apps to blur.
struct AppRow: Identifiable, Equatable {
    let id: String          // bundle ID
    let name: String
    let picked: Bool
    let playing: Bool
    let open: Bool
    let featured: Bool      // in the main list (picked or playing); the rest sit under "Other apps"
    let route: String       // the speaker (UID) this app plays on by itself; empty while it follows the shared one
    let routeName: String   // that speaker's name, for the row
    let preset: String      // the preset this app plays with by itself; empty while it follows the selected one
    let caption: String     // what the app has of its own, for the row: "Heavy · AirPods"
}

/// One entry in the speaker menu. The first one has an empty `id`: "same as the Mac's output".
struct SpeakerChoice: Identifiable, Equatable {
    let id: String
    let title: String
}

/// What the popover shows. AppDelegate keeps it current; the views read it and call back into
/// AppDelegate. View state (hover, what's open) lives here too, because @State is a macro and needs
/// Xcode's macro plugins to compile.
final class Model: ObservableObject {
    @Published var enabled = true
    @Published var status = ""               // the one line under the name
    @Published var flowing = false           // sound is passing through right now
    @Published var notice: Notice?
    @Published var rows: [AppRow] = []
    @Published var positions = [Float](repeating: 0, count: params.count)   // slider positions, 0…1
    @Published var presetNames: [String] = []
    @Published var preset = 0                // the selected preset; the editor's sliders change it
    @Published var editing = false           // the preset editor is open
    @Published var showOthers = false        // "Other apps" is open
    @Published var hover = ""                // the app row under the pointer
    @Published var speakers: [SpeakerChoice] = []
    @Published var speakerName = ""          // the speaker picked for the blurred apps; empty for "Default Speakers"
    @Published var outputUID = ""
    @Published var outputs: [SpeakerChoice] = []   // the connected speakers, for an app's own speaker menu
    @Published var page = ""                 // the app whose row is open; the preset section then shows that app's preset
    @Published var sharedPreset = 0          // the preset that apps without one of their own play with
    @Published var sharedName = ""           // the speaker the blurred apps share right now
    @Published var login = false
    @Published var hotkey = true
    @Published var welcomeStep = 0
}

let paramIndex = Dictionary(uniqueKeysWithValues: params.enumerated().map { ($0.element.key, $0.offset) })

// MARK: Views

/// The one accent colour: macOS's own indigo, the colour the system gives Focus. It marks what is
/// switched on. It is fixed, not the Mac's accent setting, so "on" never turns grey for someone who
/// uses Graphite. (To follow the Mac's setting instead, make this `Color.accentColor`.)
let accent = Color.indigo

/// The popover's three text sizes. The name is the logo and the largest. Everything else is a heading
/// (the section titles) or a subheading (whatever sits under them: names, chips, labels, values).
let logoSize: CGFloat = 15, headingSize: CGFloat = 13, subSize: CGFloat = 12

/// The accent for small glyphs. Plain indigo is too dim to read on the dark popover, so it is lifted there.
func accentInk(_ scheme: ColorScheme) -> Color {
    scheme == .dark ? Color(red: 0.49, green: 0.48, blue: 1) : accent
}

/// Lays its children out left to right and wraps them onto new lines (the preset chips).
struct Flow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let given = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let maxW = given ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: given ?? widest, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

/// A slider drawn as one filled bar with its name or icon inside, like the ones in Control Center:
/// a big target that shows its value at a glance. Drag anywhere on it.
struct Bar: View {
    let name: String            // what it sets, for VoiceOver
    let text: String            // the value as the user reads it
    let value: Float            // 0…1
    let fill: Color
    let edge: Color
    var symbol: String? = nil   // an icon at the left, or…
    var label: String? = nil    // …a name at the left
    let set: (Float) -> Void

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let x = w * CGFloat(min(1, max(0, value)))
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.08))
                Rectangle().fill(fill).frame(width: x)
                Rectangle().fill(edge).frame(width: 2).offset(x: min(max(0, x - 1), max(0, w - 2)))
                HStack(spacing: 6) {
                    if let symbol {
                        Image(systemName: symbol).font(.system(size: subSize, weight: .medium)).frame(width: 18)
                    }
                    if let label { Text(label).font(.system(size: subSize)) }
                    Spacer(minLength: 4)
                    Text(text).font(.system(size: subSize)).monospacedDigit().foregroundStyle(.secondary)
                }
                .padding(.horizontal, 9)
                .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { e in
                set(Float(min(1, max(0, e.location.x / max(1, w)))))
            })
        }
        .frame(height: 26)
        .accessibilityElement()
        .accessibilityLabel(name)
        .accessibilityValue(text)
        .accessibilityAdjustableAction { direction in
            if direction == .increment { set(min(1, value + 0.05)) }
            else if direction == .decrement { set(max(0, value - 0.05)) }
        }
    }
}

/// What opens from the menu bar icon: on/off, which apps, which preset, how loud, where it plays.
struct PopoverView: View {
    @ObservedObject var m: Model
    let app: AppDelegate
    @Environment(\.colorScheme) var scheme

    /// Blurred sound is flowing right now: the playing indicators light up in the accent colour.
    var live: Bool { m.enabled && m.flowing }

    /// The app picked in the list, if any. The preset section is then that app's, not the global one.
    var openRow: AppRow? { m.rows.first { $0.id == m.page } }
    /// An app is picked and it has no preset of its own: it plays with the global one.
    var followsGlobal: Bool { openRow?.preset.isEmpty ?? false }

    func sectionTitle(_ s: String) -> some View {
        Text(s).font(.system(size: headingSize, weight: .semibold)).foregroundStyle(.secondary)
    }

    func slider(_ key: String, symbol: String? = nil) -> some View {
        let i = paramIndex[key]!, p = params[i], pos = m.positions[i]
        // Sliders stay neutral, like the ones in Control Center. The accent is kept for what is switched on.
        let fill = Color.primary.opacity(0.14), edge = Color.primary.opacity(0.45)
        return Bar(name: p.title, text: p.format(p.value(at: pos)), value: pos, fill: fill, edge: edge,
                   symbol: symbol, label: symbol == nil ? p.title : nil) { app.setPosition(i, $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let n = m.notice { noticeCard(n).padding(.top, 10) }
            appList.padding(.top, 14)
            presets.padding(.top, 14)
        }
        .padding(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
        .frame(width: 320)
        .animation(.easeOut(duration: 0.3), value: m.flowing)
    }

    // The name stays put; the line under it says what is happening.
    var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(appName).font(.system(size: logoSize, weight: .semibold))
                    if live {
                        Image(systemName: "waveform")
                            .font(.system(size: subSize, weight: .semibold))
                            .foregroundStyle(accentInk(scheme))
                            .symbolEffect(.variableColor.iterative, isActive: true)
                            .accessibilityLabel("Sound is playing")
                    }
                }
                Text(m.status).font(.system(size: subSize)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Menu {
                Toggle("Open at Login", isOn: Binding(get: { m.login }, set: { _ in app.toggleLogin() }))
                Toggle("Keyboard Shortcut (⌃⌥B)", isOn: Binding(get: { m.hotkey }, set: { app.setHotkey($0) }))
                Divider()
                Button("About \(appName)") { app.showAbout() }
                Button("Quit \(appName)") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .font(.system(size: subSize))
            .help("Options")
            .accessibilityLabel("Options")
            Toggle(appName, isOn: Binding(get: { m.enabled }, set: { app.setEnabled($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(accent)
                .help(m.hotkey ? "Turn \(appName) on or off (⌃⌥B)" : "Turn \(appName) on or off")
        }
    }

    func noticeCard(_ n: Notice) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: subSize))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(n.text).font(.system(size: subSize)).fixedSize(horizontal: false, vertical: true)
                if let b = n.button {
                    Button(b) { app.noticeAction() }.controlSize(.small).font(.system(size: subSize))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    // A row has three targets. The switch at its right end turns blur on or off for that app; it then
    // plays with the global preset until it is given its own. The speaker menu beside it, on apps that
    // are blurred, says where that app plays. The rest of the row picks the app: the preset section
    // further down becomes that app's. Nothing opens under the row.
    func appRow(_ r: AppRow) -> some View {
        let hovered = m.hover == r.id, open = m.page == r.id
        let back = Color.primary.opacity(open ? 0.14 : r.picked ? (hovered ? 0.1 : 0.06) : (hovered ? 0.05 : 0))
        return HStack(spacing: 6) {
            Button { app.openApp(r.id) } label: {
                HStack(spacing: 8) {
                    Image(nsImage: app.icon(for: r.id)).resizable().frame(width: 20, height: 20)
                        .opacity(r.open ? 1 : 0.5)
                    Text(r.name).font(.system(size: subSize, weight: r.picked ? .medium : .regular)).lineLimit(1)
                        .foregroundStyle(r.open ? Color.primary : Color.secondary)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    if r.picked && !r.preset.isEmpty {
                        Text(r.preset).font(.system(size: subSize)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.leading, 8)
                .frame(height: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Back to Global Presets" : "Show \(r.name) Presets")
            .accessibilityLabel("\(r.name) presets")
            .accessibilityValue(open ? "Shown" : "")
            if r.picked { routeMenu(r) }
            Toggle("Blur \(r.name)", isOn: Binding(get: { r.picked }, set: { app.setPicked(r.id, $0) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .tint(accent)
                .padding(.trailing, 8)
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(back))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(accentInk(scheme).opacity(open ? 0.7 : 0), lineWidth: 1))
        .onHover { inside in
            if inside { m.hover = r.id } else if m.hover == r.id { m.hover = "" }
        }
    }

    // Where one blurred app plays. It follows the shared speaker until it is given one of its own, and
    // then the row shows that speaker's name.
    func routeMenu(_ r: AppRow) -> some View {
        Menu {
            Picker("Play \(r.name) On", selection: Binding(get: { r.route }, set: { app.setRoute(r.id, $0) })) {
                Text("Same as Others" + (m.sharedName.isEmpty ? "" : " (\(m.sharedName))")).tag("")
                Divider()
                ForEach(m.outputs) { s in Text(s.title).tag(s.id) }
                if !r.route.isEmpty && !m.outputs.contains(where: { $0.id == r.route }) {
                    Text(r.routeName).tag(r.route)      // its speaker is disconnected: keep the choice in the list
                }
            }
            .pickerStyle(.inline)
        } label: {
            if r.route.isEmpty {
                Image(systemName: "airplayaudio")
            } else {
                Label(r.routeName, systemImage: "airplayaudio").labelStyle(.titleAndIcon)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .font(.system(size: subSize))
        .help("Play \(r.name) on a speaker of its own")
        .accessibilityLabel("Speaker for \(r.name)")
    }

    // The "Global" chip in an app's presets: the app plays with the global preset.
    func appChip(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: subSize, weight: .medium)).lineLimit(1)
                .foregroundStyle(on ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(on ? accent : Color.primary.opacity(0.07)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(on ? "Selected" : "")
    }

    @ViewBuilder var appList: some View {
        let featured = m.rows.filter(\.featured), others = m.rows.filter { !$0.featured }
        let expanded = m.showOthers || featured.isEmpty
        let shown = featured + (expanded ? others : [])
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Apps")
            if shown.isEmpty {
                Text("No apps making sound. Play Spotify, Music, or a browser.")
                    .font(.system(size: subSize)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
            } else if shown.count > 6 {
                // A long list scrolls; the half row at the bottom shows there is more.
                ScrollView {
                    VStack(spacing: 2) { ForEach(shown) { appRow($0) } }
                }
                .frame(height: 196)
            } else {
                VStack(spacing: 2) { ForEach(shown) { appRow($0) } }
            }
            if !featured.isEmpty && !others.isEmpty {
                Button { m.showOthers.toggle() } label: {
                    HStack(spacing: 5) {
                        Text(m.showOthers ? "Fewer Apps" : "Other Apps")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .rotationEffect(.degrees(m.showOthers ? 90 : 0))
                        Spacer()
                    }
                    .font(.system(size: subSize))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // One tap picks a preset. The selected one is filled with the accent colour.
    func chip(_ k: Int) -> some View {
        let on = k == m.preset && !followsGlobal, name = m.presetNames[k]
        return Button { app.choosePreset(k) } label: {
            Text(name.isEmpty ? "Untitled" : name)
                .font(.system(size: subSize, weight: .medium)).lineLimit(1)
                .foregroundStyle(on ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(on ? accent : Color.primary.opacity(0.07)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name.isEmpty ? "Untitled" : name)
        .accessibilityValue(on ? "Selected" : "")
    }

    // One level down: the selected preset's name and sound. Changes are saved as they are made.
    var drawer: some View {
        let noReverb = m.positions[paramIndex["reverb"]!] < 0.005
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Preset Name", text: Binding(
                get: { m.presetNames.indices.contains(m.preset) ? m.presetNames[m.preset] : "" },
                set: { app.renamePreset($0) }))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: subSize))
                .onSubmit { app.setEditing(false) }
                .padding(.bottom, 2)
            slider("cutoff")
            slider("reverb")
            slider("decay")                         // its length only matters when there is reverb
                .opacity(noReverb ? 0.4 : 1)
                .allowsHitTesting(!noReverb)
            slider("width")
            HStack {
                Button("Delete", role: .destructive) { app.deletePreset() }
                    .disabled(m.presetNames.count < 2)
                Spacer()
                Button("Done") { app.setEditing(false) }
            }
            .controlSize(.small)
            .font(.system(size: subSize))
            .padding(.top, 4)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    var presets: some View {
        let volume = m.positions[paramIndex["gain"]!]
        let global = m.presetNames.indices.contains(m.sharedPreset) ? m.presetNames[m.sharedPreset] : ""
        let speaker = volume < 0.005 ? "speaker.slash.fill" : volume < 0.34 ? "speaker.fill" : "speaker.wave.2.fill"
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                // Global presets, until an app is picked in the list: then they are that app's. The title
                // opens the preset's settings; the chevron turns down while they are open.
                Button { app.setEditing(!m.editing) } label: {
                    HStack(spacing: 5) {
                        sectionTitle(openRow.map { "\($0.name) Presets" } ?? "Global Presets")
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(m.editing ? 90 : 0))
                    }
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(m.editing ? "Hide Preset Settings" : "Show Preset Settings")
                .accessibilityLabel("Preset Settings")
                .accessibilityValue(m.editing ? "Open" : "Closed")
                Spacer()
                if let r = openRow {
                    Button { app.openApp(r.id) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Back to Global Presets")
                    .accessibilityLabel("Back to Global Presets")
                } else {
                    // Where blurred apps play, unless an app is given a speaker of its own on its row.
                    Menu {
                        Picker("Play Blurred Apps On", selection: Binding(get: { m.outputUID }, set: { app.chooseOutput($0) })) {
                            if let first = m.speakers.first { Text(first.title).tag(first.id) }
                            Divider()
                            ForEach(m.speakers.dropFirst()) { s in Text(s.title).tag(s.id) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Image(systemName: "airplayaudio").font(.system(size: 14, weight: .medium)).imageScale(.large)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .font(.system(size: 14, weight: .medium))
                    .help(m.sharedName.isEmpty ? "Where blurred apps play" : "Blurred apps play on \(m.sharedName)")
                    .accessibilityLabel("Speaker for blurred apps")
                    .accessibilityValue(m.sharedName)
                }
            }
            .frame(height: 24)
            Flow(spacing: 6) {
                if let r = openRow {
                    appChip("Global" + (global.isEmpty ? "" : " (\(global))"), on: r.preset.isEmpty) { app.setAppPreset(r.id, "") }
                }
                ForEach(m.presetNames.indices, id: \.self) { chip($0) }
                Button { app.newPreset() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New Preset")
                .accessibilityLabel("New Preset")
            }
            if m.editing { drawer }
            slider("gain", symbol: speaker)
        }
    }
}

/// First launch: what the app does, then the one permission it needs.
struct WelcomeView: View {
    @ObservedObject var m: Model
    let app: AppDelegate

    func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 26)
            Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 84, height: 84)
            if m.welcomeStep == 0 {
                Text("Keep the music. Blur the lyrics.")
                    .font(.system(size: 21, weight: .bold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
                VStack(alignment: .leading, spacing: 14) {
                    point("waveform", "Soften Spotify, Music, or browsers so lyrics blur out and focus stays.")
                    point("speaker.wave.2", "Keep lectures, calls, and Mac alerts sharp and untouched.")
                    point("lock", "Works fully offline. Audio never leaves your Mac.")
                }
                .padding(.top, 26)
                Spacer(minLength: 16)
                Button { app.welcomeContinue() } label: { Text("Allow Audio Access").frame(maxWidth: .infinity) }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                Text("Click “Allow” when macOS asks for System Audio Recording.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            } else {
                Text("You're set.")
                    .font(.system(size: 21, weight: .bold))
                    .padding(.top, 12)
                Text("If macOS is asking, click “Allow”. Then play some music.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
                Spacer(minLength: 16)
                Image(systemName: menuSymbolOn).font(.system(size: 28)).foregroundStyle(.secondary)
                Text("\(appName) lives in your menu bar.\nLook for this icon.")
                    .font(.system(size: 13))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
                Spacer(minLength: 16)
                Button { app.welcomeDone() } label: { Text("Open \(appName)").frame(maxWidth: .infinity) }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(EdgeInsets(top: 36, leading: 34, bottom: 26, trailing: 34))
        .frame(width: 400, height: 470)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    /// One rig for each speaker and preset in use, by "<speaker UID>|<preset number, or nothing for the
    /// selected one>" ("muted " in front for apps kept silent while their own speaker is disconnected).
    /// Most of the time there is exactly one.
    var engines: [String: Engine] = [:]
    var running: Bool { engines.values.contains { $0.running } }
    let d = UserDefaults.standard
    let model = Model()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()                    // the right-click menu
    let popover = NSPopover()
    var host: NSHostingController<PopoverView>!
    var clickMonitor: Any?
    var keyMonitor: Any?
    var liveTimer: Timer?                  // while the popover is open: is sound flowing right now?
    var liveQuiet = 0
    var welcomeWindow: NSWindow?
    var icons: [String: NSImage] = [:]
    var installed: [String: Bool] = [:]    // is a picked app on this Mac at all? Looked up once per opening.
    var hotKey: EventHotKeyRef?
    var hotKeyHandlerInstalled = false

    var enabled = true
    var onboarded = false
    var chosen: Set<String> = []
    var knownNames: [String: String] = [:]
    var apps: [String: AudioApp] = [:]
    var devices: [OutputDevice] = []
    var lastError: String?
    var lastAudible = false
    var silentTicks = 0                    // picked app says it's playing, but the tap hears nothing
    var retriedSilence = false             // rebuilt the tap once for this silence already
    var heardSinceStart = false            // any sound since the tap was (re)built
    var forceRebuild = false               // build a fresh tap on the next sync (after sleep, or a stalled stream)
    var tempFallback = false               // "Use Mac": play on the Mac until the chosen speaker is back
    var offAt = Date.distantPast           // switched off: keep playing until then, so the filter can open up first
    var gainDevice = ""                    // the speaker the current volume belongs to
    var pendingDeviceRefresh: DispatchWorkItem?
    /// Per rig: what the last failed start was for, and when to retry it.
    var failures: [String: (attempt: String, retryAt: Date, delay: TimeInterval)] = [:]
    var routes: [String: String] = [:]     // app → the speaker (UID) it plays on by itself; apps not listed follow the shared speaker
    var speakerNames: [String: String] = [:]   // UID → name, so a disconnected speaker can still be named
    var appPresets: [String: String] = [:] // app → the preset (by name) it plays with by itself; apps not listed follow the selected one
    var rigPreset: [String: Int] = [:]     // rig → the preset it plays with; rigs not listed follow the selected one
    var notice: Notice?
    var status = ""

    func applicationDidFinishLaunching(_ n: Notification) {
        var defaults: [String: Any] = ["enabled": true, "chosenApps": defaultApps, "outputUID": "",
                                       "onboarded": false, "hotkey": true,
                                       "presetIndex": defaultPreset, "gain": defaultGain,
                                       "appNames": ["com.spotify.client": "Spotify", "com.apple.Music": "Music"]]
        for (k, key) in presetKeys.enumerated() { defaults[key] = builtInPresets[defaultPreset].values[k] }
        d.register(defaults: defaults)
        enabled = d.bool(forKey: "enabled")
        onboarded = d.bool(forKey: "onboarded")
        chosen = Set(d.stringArray(forKey: "chosenApps") ?? [])
        knownNames = d.dictionary(forKey: "appNames") as? [String: String] ?? [:]
        routes = d.dictionary(forKey: "appRoutes") as? [String: String] ?? [:]
        speakerNames = d.dictionary(forKey: "speakerNames") as? [String: String] ?? [:]
        appPresets = d.dictionary(forKey: "appPresets") as? [String: String] ?? [:]
        loadPresets()

        // Was this launch the login item starting us? (Then stay quietly in the menu bar.)
        let ae = NSAppleEventManager.shared().currentAppleEvent
        let loginLaunch = ae?.paramDescriptor(forKeyword: AEKeyword(0x6C67_6974 /* 'lgit' */))?.booleanValue == true
            || (SMAppService.mainApp.status == .enabled && ProcessInfo.processInfo.systemUptime < 180)

        buildStatusItem()
        loadParams()
        refreshDevices()
        refreshApps(resort: true)
        sync()

        NotificationCenter.default.addObserver(forName: Notification.Name("HotkeyPressed"), object: nil, queue: .main) { [weak self] _ in
            self?.toggleEnabled()
        }
        setHotkey(d.bool(forKey: "hotkey"))

        // React to speakers coming and going, and to the Mac's default output changing.
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(systemObject, &addr, .main) { [weak self] _, _ in
                // Bluetooth devices appear in stages and fire several changes; act once they settle.
                self?.pendingDeviceRefresh?.cancel()
                let work = DispatchWorkItem { self?.failures = [:]; self?.refreshDevices(); self?.refreshApps(); self?.sync() }
                self?.pendingDeviceRefresh = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: work)
            }
        }
        // A picked app that starts playing gets a new audio process: tap it right away, so its
        // sound isn't heard untouched until the next 2-second check.
        var procAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(systemObject, &procAddr, .main) { [weak self] _, _ in
            self?.refreshApps(); self?.sync()
        }
        // After sleep the old audio stream can be dead while the apps stay muted: start a fresh one.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let self else { return }
                log("woke from sleep: rebuilding")
                self.forceRebuild = true; self.failures = [:]
                self.refreshDevices(); self.refreshApps(); self.sync()
            }
        }
        // Housekeeping: apps launching/quitting or starting to play.
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshApps()
            self.engines.values.forEach { $0.refreshRate() }
            self.sync()
            self.meter()
        }
        if !onboarded {
            showWelcome()
        } else if !loginLaunch {
            // Opened by hand: show where the app lives.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.showPopover() }
        }
    }

    // MARK: Menu bar icon, popover and right-click menu

    func buildStatusItem() {
        menu.delegate = self
        if let b = item.button {
            b.target = self
            b.action = #selector(statusClicked)
            b.sendAction(on: [.leftMouseDown, .rightMouseDown])
            b.toolTip = appName
        }
        host = NSHostingController(rootView: PopoverView(m: model, app: self))
        host.sizingOptions = [.preferredContentSize]      // the popover grows and shrinks with its content
        popover.contentViewController = host
        popover.behavior = .applicationDefined            // closed by us: a click elsewhere, Esc, or the icon again
        popover.animates = true
    }

    /// Click: the popover. Option-click: on/off. Right-click or Control-click: a plain menu.
    @objc func statusClicked() {
        let e = NSApp.currentEvent
        let flags = e?.modifierFlags ?? []
        if e?.type == .rightMouseDown || flags.contains(.control) {
            closePopover()
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else if flags.contains(.option) {
            toggleEnabled()
        } else if popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    func showPopover() {
        guard let b = item.button, b.window != nil, !popover.isShown, onboarded else { return }
        refreshApps(resort: true)
        if model.showOthers { model.showOthers = false }
        if model.flowing != lastAudible { model.flowing = lastAudible }
        NSApp.activate(ignoringOtherApps: true)
        let size = host.view.fittingSize
        if size.width > 0 && size.height > 0 { popover.contentSize = size }
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        host.view.window?.makeKey()
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.closePopover()
            }
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, self.popover.isShown, e.keyCode == 53, e.window === self.host.view.window else { return e }
                self.closePopover()
                return nil
            }
        }
        // The playing indicators follow the sound closely while the popover is open.
        liveTimer?.invalidate()
        _ = takePeak(\.livePeak)
        liveQuiet = 0
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            let peak = self.takePeak(\.livePeak)
            let loud = self.running && peak > 0.0018          // about −55 dBFS
            self.liveQuiet = loud ? 0 : self.liveQuiet + 1
            let flowing = loud || (self.model.flowing && self.liveQuiet < 2)
            if self.model.flowing != flowing { self.model.flowing = flowing }
        }
        RunLoop.main.add(t, forMode: .common)
        liveTimer = t
    }

    func closePopover() {
        if popover.isShown { popover.performClose(nil) }
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        liveTimer?.invalidate(); liveTimer = nil
        if model.editing { model.editing = false }
        if !model.hover.isEmpty { model.hover = "" }
        if !model.page.isEmpty { model.page = ""; show(sharedPreset) }
    }

    func applicationDidResignActive(_ n: Notification) { closePopover() }

    /// Rebuilt every time it opens, so it always shows the current state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let head = NSMenuItem(title: notice?.text ?? status, action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        if let n = notice, let b = n.button {
            let fix = NSMenuItem(title: b, action: #selector(noticeAction), keyEquivalent: "")
            fix.target = self; menu.addItem(fix)
        }
        menu.addItem(.separator())
        let toggle = NSMenuItem(title: enabled ? "Turn Off" : "Turn On", action: #selector(toggleEnabled), keyEquivalent: model.hotkey ? "b" : "")
        toggle.keyEquivalentModifierMask = [.control, .option]
        toggle.target = self
        menu.addItem(toggle)

        let speakers = NSMenuItem(title: "Play Blurred Apps On", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (k, s) in model.speakers.enumerated() {
            if k == 1 { sub.addItem(.separator()) }
            let m = NSMenuItem(title: s.title, action: #selector(menuSpeakerChosen(_:)), keyEquivalent: "")
            m.target = self; m.representedObject = s.id
            m.state = s.id == model.outputUID ? .on : .off
            sub.addItem(m)
        }
        speakers.submenu = sub
        menu.addItem(speakers)
        menu.addItem(.separator())

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self; login.state = model.login ? .on : .off
        menu.addItem(login)
        let keys = NSMenuItem(title: "Keyboard Shortcut (⌃⌥B)", action: #selector(toggleHotkey), keyEquivalent: "")
        keys.target = self; keys.state = model.hotkey ? .on : .off
        menu.addItem(keys)
        menu.addItem(.separator())
        let about = NSMenuItem(title: "About \(appName)", action: #selector(showAbout), keyEquivalent: "")
        about.target = self; menu.addItem(about)
        menu.addItem(NSMenuItem(title: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    // MARK: First run

    /// Says what the app does before macOS asks for the one permission it needs.
    func showWelcome() {
        if welcomeWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: WelcomeView(m: model, app: self)))
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.title = "Welcome to \(appName)"
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            welcomeWindow = w
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        welcomeWindow?.makeKeyAndOrderFront(nil)
    }

    /// "Allow Audio Access": this is the moment macOS shows its prompt.
    func welcomeContinue() {
        finishOnboarding()
        model.welcomeStep = 1
    }

    func welcomeDone() { welcomeWindow?.close() }

    func finishOnboarding() {
        guard !onboarded else { return }
        onboarded = true
        d.set(true, forKey: "onboarded")
        primeCapturePermission()
        // Start blurring once the prompt has had a chance to appear.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.sync() }
    }

    /// With the welcome window closed, the app lives only in the menu bar (no Dock icon).
    func windowWillClose(_ n: Notification) {
        guard let closing = n.object as? NSWindow, closing === welcomeWindow else { return }
        finishOnboarding()                           // closing the window counts as going ahead
        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.showPopover() }
        }
    }

    // MARK: Keyboard shortcut

    /// ⌃⌥B turns the app on and off from anywhere. (A Carbon hot key: it needs no extra permission.)
    func setHotkey(_ on: Bool) {
        d.set(on, forKey: "hotkey")
        if model.hotkey != on { model.hotkey = on }
        if let h = hotKey { UnregisterEventHotKey(h); hotKey = nil }
        guard on else { return }
        if !hotKeyHandlerInstalled {
            hotKeyHandlerInstalled = true
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                NotificationCenter.default.post(name: Notification.Name("HotkeyPressed"), object: nil); return noErr
            }, 1, &spec, nil, nil)
        }
        let id = EventHotKeyID(signature: OSType(0x5342_6C72), id: 1)
        if RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey) != noErr {
            log("couldn't register the Control-Option-B shortcut (another app may be using it)")
        }
    }

    @objc func toggleHotkey() { setHotkey(!model.hotkey) }

    // MARK: Loading

    /// The app's icon for the list, looked up once.
    func icon(for id: String) -> NSImage {
        if let i = icons[id] { return i }
        let img = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.icon
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSWorkspace.shared.icon(for: .application)
        icons[id] = img
        return img
    }

    /// Gives one rig's filter its sound: the sliders of the preset it plays with (an app's own, or the
    /// shared one when `preset` is nil) and the shared volume.
    func applyParams(to dsp: DSP, preset: Int?) {
        let index = preset ?? sharedPreset
        let values = presetList.indices.contains(index) ? presetList[index].values : nil
        for p in params {
            let lo = min(p.lo, p.hi), hi = max(p.lo, p.hi)
            var val = d.float(forKey: p.key)
            if let k = presetKeys.firstIndex(of: p.key), let values, values.indices.contains(k) { val = values[k] }
            val = max(lo, min(hi, val))
            p.set(dsp, val)
            p.toggle?(dsp, p.position(of: val) > 0.005)       // an effect at zero is off
        }
    }

    func applyAll() {
        for (key, e) in engines { applyParams(to: e.dsp, preset: rigPreset[key]) }
    }

    func loadParams() {
        applyAll()
        for (i, p) in params.enumerated() {
            let lo = min(p.lo, p.hi), hi = max(p.lo, p.hi)
            model.positions[i] = p.position(of: max(lo, min(hi, d.float(forKey: p.key))))
        }
    }

    /// A rig for one more speaker or preset.
    func newEngine(preset: Int?) -> Engine {
        let e = Engine()
        applyParams(to: e.dsp, preset: preset)
        e.dsp.bypass = !enabled
        return e
    }

    func stopAll() {
        for e in engines.values { e.stop() }
        engines = [:]; rigPreset = [:]
    }

    /// The preset one app plays with by itself (its place in the list), or nil while it follows the selected one.
    /// True when a preset leaves the sound alone: its sliders are all at zero. (Reverb Length is not
    /// counted: with Reverb at zero there is nothing for it to lengthen.)
    func isClean(_ k: Int) -> Bool {
        guard presetList.indices.contains(k) else { return false }
        return zip(presetKeys, presetList[k].values).allSatisfy { key, v in
            guard key != "decay", let p = params.first(where: { $0.key == key }) else { return true }
            return p.position(of: v) <= 0.005
        }
    }

    func ownPreset(of app: String) -> Int? {
        guard let n = appPresets[app] else { return nil }
        return presetList.firstIndex { $0.name == n }
    }

    /// The loudest reading across the rigs since the last look; each one starts counting afresh.
    func takePeak(_ kp: ReferenceWritableKeyPath<DSP, Float>) -> Float {
        var peak: Float = 0
        for e in engines.values {
            peak = max(peak, e.dsp[keyPath: kp])
            e.dsp[keyPath: kp] = 0
        }
        return peak
    }

    // MARK: Presets

    var presetList: [Preset] = []
    var selectedPreset = 0      // the preset on show in the preset section: the open app's, otherwise the shared one
    var sharedPreset = 0        // the preset that apps without one of their own play with

    /// Reads the saved presets. The first time there are none yet: it starts from the built-in ones, and
    /// keeps the sound the user already had (as "My Preset" if it matches none of them).
    func loadPresets() {
        if let raw = d.array(forKey: "presets") as? [[String: Any]] {
            presetList = raw.compactMap { r in
                guard let n = r["name"] as? String, let v = r["values"] as? [NSNumber], v.count == presetKeys.count else { return nil }
                return Preset(name: oldPresetNames[n] ?? n, values: v.map(\.floatValue))
            }
        }
        // "Clean" arrived in 1.1. Installs that saved their presets before then are given it once.
        if !d.bool(forKey: "addedClean") {
            d.set(true, forKey: "addedClean")
            if !presetList.isEmpty, !presetList.contains(where: { $0.name == cleanPreset.name }) { presetList.append(cleanPreset) }
        }
        if presetList.isEmpty {
            let cur = presetKeys.map { d.float(forKey: $0) }
            presetList = builtInPresets
            if let k = presetList.firstIndex(where: { p in zip(p.values, cur).allSatisfy { abs($0 - $1) <= 0.001 * max(1, abs($0)) } }) {
                selectedPreset = k
            } else {
                presetList.append(Preset(name: "My Preset", values: cur))
                selectedPreset = presetList.count - 1
            }
        } else {
            selectedPreset = min(max(0, d.integer(forKey: "presetIndex")), presetList.count - 1)
        }
        sharedPreset = selectedPreset
        for (k, key) in presetKeys.enumerated() { d.set(presetList[selectedPreset].values[k], forKey: key) }
        savePresets()
    }

    func savePresets() {
        d.set(presetList.map { ["name": $0.name, "values": $0.values] }, forKey: "presets")
        d.set(sharedPreset, forKey: "presetIndex")
        let names = presetList.map(\.name)
        if model.presetNames != names { model.presetNames = names }
        if model.preset != selectedPreset { model.preset = selectedPreset }
        if model.sharedPreset != sharedPreset { model.sharedPreset = sharedPreset }
    }

    /// A chip in the preset section. With an app's row open it gives that app the preset; otherwise it
    /// sets the one that apps without their own play with.
    func choosePreset(_ k: Int) {
        guard presetList.indices.contains(k) else { return }
        if model.page.isEmpty {
            sharedPreset = k
        } else {
            appPresets[model.page] = presetList[k].name
            d.set(appPresets, forKey: "appPresets")
        }
        show(k)
        refreshApps()
        sync()
    }

    /// Puts one preset on show in the preset section: its chip is lit and the sliders are its sliders.
    func show(_ k: Int) {
        guard presetList.indices.contains(k) else { return }
        selectedPreset = k
        for (j, key) in presetKeys.enumerated() { d.set(presetList[k].values[j], forKey: key) }
        savePresets()
        loadParams()
    }

    /// Opens one app's row, or closes it if it is the open one. The preset section follows: it shows
    /// the open app's preset, and the shared one when no row is open.
    func openApp(_ id: String) {
        model.page = model.page == id ? "" : id
        show(model.page.isEmpty ? sharedPreset : ownPreset(of: id) ?? sharedPreset)
    }

    /// "+": a copy of the current preset, opened for naming and tuning.
    func newPreset() {
        var name = "My Preset", n = 2
        while presetList.contains(where: { $0.name == name }) { name = "My Preset \(n)"; n += 1 }
        presetList.append(Preset(name: name, values: presetKeys.map { d.float(forKey: $0) }))
        choosePreset(presetList.count - 1)
        model.editing = true
    }

    func renamePreset(_ name: String) {
        let name = String(name.prefix(40))
        guard presetList.indices.contains(selectedPreset), presetList[selectedPreset].name != name else { return }
        let old = presetList[selectedPreset].name
        presetList[selectedPreset].name = name
        for (a, n) in appPresets where n == old { appPresets[a] = name }     // apps that use it keep using it
        d.set(appPresets, forKey: "appPresets")
        savePresets()
        refreshApps()
    }

    func deletePreset() {
        guard presetList.count > 1, presetList.indices.contains(selectedPreset) else { return }     // always keep one
        let k = selectedPreset, removed = presetList[k].name
        presetList.remove(at: k)
        appPresets = appPresets.filter { $0.value != removed }      // apps that used it follow the shared one again
        d.set(appPresets, forKey: "appPresets")
        if sharedPreset > k || sharedPreset >= presetList.count { sharedPreset = max(0, sharedPreset - 1) }
        model.editing = false
        show(model.page.isEmpty ? sharedPreset : ownPreset(of: model.page) ?? sharedPreset)
        refreshApps()
        sync()
    }

    func setEditing(_ on: Bool) { if model.editing != on { model.editing = on } }

    // MARK: State

    func refreshDevices() {
        devices = outputDevices()
        let saved = d.string(forKey: "outputUID") ?? ""
        let defName = defaultOutputDevice().flatMap { id in devices.first { $0.id == id }?.name }
        var list = [SpeakerChoice(id: "", title: "Default Speakers" + (defName.map { " (\($0))" } ?? ""))]
        let outs = devices.map { SpeakerChoice(id: $0.uid, title: $0.name) }
        list += outs
        if !saved.isEmpty && !devices.contains(where: { $0.uid == saved }) {
            // Remember the choice even while that speaker is off, and show it as disconnected.
            list.append(SpeakerChoice(id: saved, title: (d.string(forKey: "outputName") ?? "Speaker") + " (not connected)"))
        }
        let shared = currentOutput().0?.name ?? ""
        if model.speakers != list { model.speakers = list }
        if model.outputs != outs { model.outputs = outs }
        if model.sharedName != shared { model.sharedName = shared }
        if model.outputUID != saved { model.outputUID = saved }
    }

    /// The speaker a saved choice plays on right now ("" is the Mac's own output), and whether that is
    /// a stand-in because the chosen one is missing.
    func output(for saved: String) -> (OutputDevice?, fallback: Bool) {
        if !saved.isEmpty, let dev = devices.first(where: { $0.uid == saved }) { return (dev, false) }
        let def = defaultOutputDevice().flatMap { id in devices.first { $0.id == id } }
        return (def, !saved.isEmpty)
    }

    /// The same for the speaker the blurred apps share (the one picked in the header).
    func currentOutput() -> (OutputDevice?, fallback: Bool) { output(for: d.string(forKey: "outputUID") ?? "") }

    /// The speaker choice one app follows: its own if it has one, otherwise the shared one.
    func setting(for app: String) -> String { routes[app] ?? d.string(forKey: "outputUID") ?? "" }

    /// What to call a speaker, connected or not.
    func name(of uid: String) -> String {
        if let dev = devices.first(where: { $0.uid == uid }) { return dev.name }
        if let n = speakerNames[uid] { return n }
        return (uid == d.string(forKey: "outputUID") ? d.string(forKey: "outputName") : nil) ?? "Speaker"
    }

    /// Apps that have audio now, plus every picked app that is on this Mac (even when it isn't running).
    /// Picked and playing apps go in the main list, the rest under "Other Apps". Both are worked out
    /// again only when the popover opens (`resort`), so a row doesn't jump away while it is being picked.
    func refreshApps(resort: Bool = false) {
        apps = audioApps()
        for (b, a) in apps where knownNames[b] != a.name { knownNames[b] = a.name; d.set(knownNames, forKey: "appNames") }
        if resort { installed = [:] }
        for b in chosen where apps[b] == nil && installed[b] == nil {
            installed[b] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) != nil
        }
        let old = Dictionary(uniqueKeysWithValues: model.rows.enumerated().map { ($0.element.id, ($0.offset, $0.element.featured)) })
        let ids = Set(apps.keys).union(chosen).filter { apps[$0] != nil || installed[$0] != false }
        var rows = ids.map { b -> AppRow in
            let picked = chosen.contains(b), playing = apps[b]?.playing == true
            let route = routes[b] ?? ""
            var routeName = route.isEmpty ? "" : name(of: route)
            if routeName.count > 16 { routeName = String(routeName.prefix(15)) + "…" }
            if !route.isEmpty && !devices.contains(where: { $0.uid == route }) { routeName += " (off)" }
            let preset = ownPreset(of: b).map { presetList[$0].name } ?? ""
            var caption = [preset, routeName].filter { !$0.isEmpty }.joined(separator: " · ")
            if caption.count > 24 { caption = String(caption.prefix(23)) + "…" }
            return AppRow(id: b, name: knownNames[b] ?? b, picked: picked, playing: playing,
                          open: apps[b] != nil || !NSRunningApplication.runningApplications(withBundleIdentifier: b).isEmpty,
                          featured: resort ? picked || playing : old[b]?.1 ?? (picked || playing),
                          route: route, routeName: routeName, preset: preset, caption: caption)
        }
        let byName = { (a: AppRow, b: AppRow) in a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending }
        rows.sort { a, b in
            if resort { return a.picked != b.picked ? a.picked : byName(a, b) }
            switch (old[a.id]?.0, old[b.id]?.0) {          // keep the shown order; newcomers go last
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return byName(a, b)
            }
        }
        if rows != model.rows { model.rows = rows }
        if !model.page.isEmpty && !rows.contains(where: { $0.id == model.page }) { model.page = ""; show(sharedPreset) }
    }

    /// Our earlier apps tap the same apps; with one of them running too, every song would play twice.
    func otherCopies() -> [String] {
        earlierApps.filter { $0.key != Bundle.main.bundleIdentifier
                             && !NSRunningApplication.runningApplications(withBundleIdentifier: $0.key).isEmpty }
            .map { $0.value }.sorted()
    }

    /// Each speaker keeps its own volume: headphones and a big speaker are rarely right at the same level.
    func useVolume(of uid: String) {
        guard uid != gainDevice else { return }
        gainDevice = uid
        var gains = d.dictionary(forKey: "speakerGains") as? [String: Double] ?? [:]
        if let g = gains[uid] {
            d.set(Float(g), forKey: "gain")
            loadParams()
        } else {
            gains[uid] = Double(d.float(forKey: "gain"))
            d.set(gains, forKey: "speakerGains")
        }
    }

    /// Makes the audio match the switches: which apps, on which speakers. There is one rig per speaker
    /// in use, and each is rebuilt only when something about it changed.
    func sync() {
        let paused = !otherCopies().isEmpty
        let on = enabled || Date() < offAt
        let (out, fallback) = currentOutput()       // the shared speaker: the header button and the notices describe it

        // Where each picked app that has sound plays, and which chosen speakers are disconnected.
        var plan: [(procs: [AudioObjectID], dev: OutputDevice, missing: Bool, preset: Int?)] = []
        var gone: [String] = []
        for b in chosen.sorted() {
            guard let procs = apps[b]?.procs, !procs.isEmpty else { continue }
            let saved = setting(for: b)
            let (dev, missing) = output(for: saved)
            if missing && !gone.contains(saved) { gone.append(saved) }
            if let dev { plan.append((procs: procs, dev: dev, missing: missing, preset: ownPreset(of: b))) }
        }
        if gone.isEmpty { tempFallback = false }
        if let out { useVolume(of: out.uid) }

        var wanted: [String: (procs: [AudioObjectID], out: OutputDevice, silenced: Bool, preset: Int?)] = [:]
        if on && onboarded && !paused {
            for p in plan {
                // With its speaker gone, an app stays captured but silent (so music doesn't blast over a
                // lecture on the Mac's speakers) until the user says "Use Mac".
                let silenced = p.missing && !tempFallback
                // Apps share a rig when they play on the same speaker with the same preset.
                let key = (silenced ? "muted " : "") + p.dev.uid + "|" + (p.preset.map { "\($0)" } ?? "")
                wanted[key, default: (procs: [], out: p.dev, silenced: silenced, preset: p.preset)].procs += p.procs
            }
        }

        if wanted.isEmpty {
            if !engines.isEmpty { stopAll() }
            lastError = nil; failures = [:]; forceRebuild = false
        } else {
            // A rig nobody plays on any more keeps going for a moment, so its apps are never heard
            // untouched while their new rig takes over.
            for (key, e) in engines where wanted[key] == nil {
                engines[key] = nil; rigPreset[key] = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { e.stop() }
            }
            var error: String? = nil
            for (key, w) in wanted {
                let procs = w.procs.sorted()
                let e = engines[key] ?? newEngine(preset: w.preset)
                engines[key] = e; rigPreset[key] = w.preset
                e.dsp.silenced = w.silenced
                guard !e.running || e.tapped != procs || forceRebuild else { continue }
                // After a failure, retry the same thing with growing gaps (2, 4, 8… up to 60 s), not every tick.
                let attempt = "\(procs)", last = failures[key]
                if let last, last.attempt == attempt, Date() < last.retryAt, !forceRebuild {
                    error = "Trying again in \(Int(last.delay)) s"
                } else if let err = e.start(procs: procs, output: w.out) {
                    log("start failed: \(err)")
                    let delay: TimeInterval = last?.attempt == attempt ? min((last?.delay ?? 1) * 2, 60) : 2
                    failures[key] = (attempt: attempt, retryAt: Date().addingTimeInterval(delay), delay: delay)
                    error = "Trying again in \(Int(delay)) s"
                } else {
                    failures[key] = nil
                }
            }
            failures = failures.filter { wanted[$0.key] != nil }
            forceRebuild = false
            lastError = error
        }
        updateStatus(out: out, fallback: fallback, gone: gone, paused: paused)
    }

    func updateStatus(out: OutputDevice?, fallback: Bool, gone: [String], paused: Bool) {
        let chosenName = d.string(forKey: "outputName") ?? "Speaker"
        let routed = !(d.string(forKey: "outputUID") ?? "").isEmpty     // a speaker of its own, not "Default Speakers"
        func names(_ ids: [String], waiting: Bool = false) -> String {
            let n = ids.map { knownNames[$0] ?? $0 }.sorted()
            if n.count == 1 { return n[0] }
            if waiting { return n.count == 2 ? "\(n[0]) or \(n[1])" : "your apps" }
            return "\(n[0]) & \(n.count - 1) other app\(n.count == 2 ? "" : "s")"
        }
        let usable = Array(chosen).filter { apps[$0] != nil || installed[$0] != false }
        let playing = Array(chosen).filter { apps[$0]?.playing == true }
        // Apps whose own speaker is disconnected are kept silent until the user says "Use Mac".
        let muted = !gone.isEmpty && !tempFallback
        let heard = muted ? playing.filter { !gone.contains(setting(for: $0)) } : playing
        let allMuted = muted && heard.isEmpty
        let goneName = gone.first.map { name(of: $0) } ?? chosenName
        let denied = enabled && silentTicks >= 3 && !heardSinceStart

        if !enabled { status = "Off" }
        else if !onboarded { status = "Setting up…" }
        else if paused { status = "Paused" }
        else if let e = lastError, !running { status = "Couldn't start. \(e)" }
        else if usable.isEmpty { status = "Pick an app below" }
        else if denied { status = "Audio access turned off" }
        else if allMuted { status = "Muted · \(goneName) disconnected" }
        else if running && !heard.isEmpty {
            // Name the speaker when everything plays on one that was picked by hand.
            let places = Set(heard.map { setting(for: $0) })
            var place = ""
            if places.count == 1, let uid = places.first, !uid.isEmpty, !gone.contains(uid) { place = " on \(name(of: uid))" }
            let untouched = heard.allSatisfy { isClean(ownPreset(of: $0) ?? sharedPreset) }
            status = "\(untouched ? "Playing" : "Blurring") \(names(heard))" + place
        } else {
            status = "Waiting for sound from \(names(usable, waiting: true))"
        }

        // Problems the user can do something about, most important first.
        var n: Notice? = nil
        let others = otherCopies()
        let builtIn = builtInOutput(devices)
        if denied {
            n = Notice(text: "\(appName) can't hear your apps. Allow it under System Audio Recording.",
                       button: "Allow…", action: .openPrivacy)
        } else if !others.isEmpty {
            n = Notice(text: "Paused while the older \(others.joined(separator: " and ")) app is open, so songs don't play twice. Quit \(others.count > 1 ? "them" : "it") to continue.",
                       button: nil, action: .info)
        } else if enabled, muted {
            n = Notice(text: "\(goneName) is disconnected. " + (allMuted ? "Your music is" : "What plays there is") + " muted until it's back.",
                       button: "Use Mac", action: .useMac)
        } else if enabled, running, !fallback, routed, let out, let builtIn, out.uid != builtIn.uid,
                  defaultOutputDevice() == out.id {
            n = Notice(text: "Everything else is playing on \(out.name) too.",
                       button: "Use \(builtIn.name)", action: .useBuiltIn)
        }
        notice = n

        var speakerName = routed ? (fallback ? "\(chosenName) (off)" : (out?.name ?? chosenName)) : ""
        if speakerName.count > 28 { speakerName = String(speakerName.prefix(27)) + "…" }

        if model.enabled != enabled { model.enabled = enabled }
        if model.status != status { model.status = status }
        if model.notice != notice { model.notice = notice }
        if model.speakerName != speakerName { model.speakerName = speakerName }
        let login = SMAppService.mainApp.status == .enabled
        if model.login != login { model.login = login }

        // The icon is the switch at a glance: filled when on, a dimmed outline when off.
        let symbol = notice != nil && notice?.action != .useBuiltIn ? "exclamationmark.triangle"
            : enabled ? menuSymbolOn : menuSymbolOff
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: appName)
        if item.button?.image == nil { item.button?.title = enabled ? "◉" : "○" }
        item.button?.appearsDisabled = !enabled
        item.button?.toolTip = "\(appName): " + status
    }

    func meter() {
        let i = takePeak(\.inPeak)
        for e in engines.values { e.dsp.outPeak = 0 }
        let audible = running && i > 0.0005
        if audible != lastAudible { log(audible ? String(format: "audio flowing (peak %.3f)", i) : "silent"); lastAudible = audible }
        if liveTimer == nil && model.flowing != audible { model.flowing = audible }
        // If macOS denied "System Audio Recording", the tap still mutes the apps but delivers silence.
        // There is no public API to read that permission, so infer it: a picked app reports it is
        // playing, yet nothing arrives for ~6 s. (A paused player can also look like this, so we only
        // show a hint and never stop on our own.)
        let pickedPlaying = chosen.contains { apps[$0]?.playing == true }
        silentTicks = running && pickedPlaying && !audible ? silentTicks + 1 : 0
        if audible { retriedSilence = false; heardSinceStart = true }
        if !running { heardSinceStart = false }
        if silentTicks == 3 && !heardSinceStart {
            log("playing but silent: permission may be denied")
            // A tap made before the user clicked Allow may stay silent; rebuild it once.
            if !retriedSilence { retriedSilence = true; silentTicks = 0; stopAll() }
            sync()
        } else if silentTicks == 6 && heardSinceStart && !retriedSilence {
            // It was working and went quiet while the app says it is playing: the stream may have stalled
            // (a Bluetooth hiccup, a device that changed). Build a fresh tap once; the old one keeps the
            // apps muted until the new one has taken over.
            log("playing but silent after sound: rebuilding the tap")
            retriedSilence = true; forceRebuild = true
            sync()
        }
    }

    // MARK: Actions (called by the views and the menus)

    func setEnabled(_ on: Bool) {
        enabled = on
        d.set(on, forKey: "enabled")
        for e in engines.values { e.dsp.bypass = !on }
        if !on && running {
            // Let the filter open up before letting go, so switching off is a short glide, not a click.
            offAt = Date().addingTimeInterval(0.16)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in self?.sync() }
        }
        sync()
    }

    @objc func toggleEnabled() { setEnabled(!enabled) }

    func setPicked(_ id: String, _ on: Bool) {
        if on { chosen.insert(id) } else { chosen.remove(id) }
        d.set(Array(chosen).sorted(), forKey: "chosenApps")
        refreshApps()
        sync()
    }

    func chooseOutput(_ uid: String) {
        d.set(uid, forKey: "outputUID")
        if let dev = devices.first(where: { $0.uid == uid }) { d.set(dev.name, forKey: "outputName") }
        refreshDevices()
        sync()
    }

    /// Gives one app a preset of its own. An empty name puts it back on the selected one.
    func setAppPreset(_ app: String, _ name: String) {
        appPresets[app] = name.isEmpty ? nil : name
        d.set(appPresets, forKey: "appPresets")
        if app == model.page { show(ownPreset(of: app) ?? sharedPreset) }     // the preset section follows the open app
        refreshApps()
        sync()
    }

    /// Gives one app a speaker of its own. An empty UID puts it back on the shared one.
    func setRoute(_ app: String, _ uid: String) {
        if uid.isEmpty {
            routes[app] = nil
        } else {
            routes[app] = uid
            if let dev = devices.first(where: { $0.uid == uid }) {
                speakerNames[uid] = dev.name
                d.set(speakerNames, forKey: "speakerNames")
            }
        }
        d.set(routes, forKey: "appRoutes")
        refreshApps()
        sync()
    }

    @objc func menuSpeakerChosen(_ m: NSMenuItem) { chooseOutput(m.representedObject as? String ?? "") }

    @objc func noticeAction() {
        switch notice?.action {
        case .openPrivacy:
            // Opens Privacy & Security › Screen & System Audio Recording.
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(u)
            }
        case .useBuiltIn:
            if let b = builtInOutput(devices), !setDefaultOutput(b.id) { log("couldn't set default output") }
            refreshDevices(); sync()
        case .useMac:
            tempFallback = true
            sync()
        default: break
        }
    }

    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        do {
            if s.status == .enabled { try s.unregister() } else { try s.register() }
        } catch {
            log("login item: \(error)")
        }
        if s.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        model.login = s.status == .enabled
    }

    func setPosition(_ i: Int, _ pos: Float) {
        let p = params[i], val = p.value(at: pos)
        d.set(val, forKey: p.key)
        model.positions[i] = pos
        if let k = presetKeys.firstIndex(of: p.key), presetList.indices.contains(selectedPreset) {
            // One of the preset's sliders: it changes the selected preset.
            presetList[selectedPreset].values[k] = val
            d.set(presetList.map { ["name": $0.name, "values": $0.values] }, forKey: "presets")
        } else if p.key == "gain", !gainDevice.isEmpty {
            // Volume belongs to the speaker it was set on.
            var gains = d.dictionary(forKey: "speakerGains") as? [String: Double] ?? [:]
            gains[gainDevice] = Double(val)
            d.set(gains, forKey: "speakerGains")
        }
        applyAll()      // every rig that plays with this preset (or, for Volume, every rig)
    }

    @objc func showAbout() {
        closePopover()
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    /// Opening the app again while it runs (Finder, Spotlight, Launchpad) shows the popover.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !onboarded { showWelcome() } else { showPopover() }
        return false
    }

    func applicationWillTerminate(_ n: Notification) { stopAll() }
}

// MARK: - Self-test (no UI): run the executable with `--selftest`. It lists audio apps and devices and tries a 3 s tap.

if CommandLine.arguments.contains("--selftest") {
    let apps = audioApps()
    print("sandboxed:", ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil)
    print("devices:", outputDevices().map(\.name))
    if let cur = defaultOutputDevice() { print("can set default output (to the same device):", setDefaultOutput(cur)) }
    print("built-in output:", builtInOutput(outputDevices())?.name ?? "none")
    print("audio apps:", apps.values.map { "\($0.name)(\($0.procs.count)\($0.playing ? ", playing" : ""))" }.sorted())
    if let target = apps.values.first(where: { $0.playing }) ?? apps.values.first,
       let defID = defaultOutputDevice(), let out = outputDevices().first(where: { $0.id == defID }) {
        let e = Engine()
        let err = e.start(procs: target.procs, output: out)
        print("tap \(target.name) → \(out.name):", err ?? "ok")
        if err == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(3))
            print(String(format: "input peak over 3 s: %.4f", e.dsp.inPeak))
            e.stop()
        }
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)     // a menu bar app; the Dock icon shows only while the welcome window is open

// The menu bar shows only while the welcome window is open, but its shortcuts (⌘Q, ⌘W, and
// copy and paste in the preset name field) work whenever the app has the keyboard.
let mainMenu = NSMenu()
let appItem = NSMenuItem(); mainMenu.addItem(appItem)
let appMenu = NSMenu()
appMenu.addItem(withTitle: "About \(appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
appMenu.addItem(.separator())
appMenu.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu
let editItem = NSMenuItem(); mainMenu.addItem(editItem)
let editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
editMenu.addItem(.separator())
editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = editMenu
let winItem = NSMenuItem(); mainMenu.addItem(winItem)
let winMenu = NSMenu(title: "Window")
winMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
winItem.submenu = winMenu
app.mainMenu = mainMenu
app.windowsMenu = winMenu
signal(SIGTERM) { _ in DispatchQueue.main.async { NSApp.terminate(nil) } }
app.run()
