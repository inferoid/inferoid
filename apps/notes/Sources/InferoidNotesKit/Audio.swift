import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Converts any PCM buffer to 16 kHz mono Float32 (what the speech model expects).
final class MonoResampler {
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        if inFormat == nil || inFormat! != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: outFormat)
            converter?.downmix = true
            inFormat = buffer.format
        }
        guard let converter, buffer.frameLength > 0 else { return [] }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return [] }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = out.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }
}

enum CaptureError: LocalizedError {
    case noMicrophone, coreAudio(String, OSStatus)
    var errorDescription: String? {
        switch self {
        case .noMicrophone: return "No microphone found."
        case let .coreAudio(step, status): return "System audio capture failed at \(step) (error \(status))."
        }
    }
}

/// A microphone (any device with input channels) that macOS lists.
struct AudioInputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    /// kAudioDeviceTransportType*: built-in, USB, Bluetooth, virtual, aggregate.
    var transport: UInt32 = 0

    /// A software device another app installed (screen mirroring, webcam apps, mixers). It often sends no sound.
    var isVirtual: Bool {
        transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate
    }
    var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }

    /// Every device with at least one input channel, in the order macOS lists them.
    static func all() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return AudioInputDevice(id: id, uid: uid, name: name, transport: uint32(id, kAudioDevicePropertyTransportType))
        }
    }

    /// The input macOS uses for every app (System Settings > Sound > Input).
    static func systemDefault() -> AudioInputDevice? {
        let id = uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        return all().first { $0.id == id }
    }

    /// Makes this the input for every app, so a call app set to "Same as System" hears the same microphone.
    @discardableResult
    func makeSystemDefault() -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &value) == noErr
    }

    /// The built-in microphone, if this Mac has one.
    static func builtIn() -> AudioInputDevice? { all().first { $0.isBuiltIn } }

    /// The device with this UID, if it is connected now.
    static func find(uid: String) -> AudioInputDevice? { all().first { $0.uid == uid } }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// Your side of the call: the microphone picked in the meeting view, or the Mac's default input.
final class MicCapture {
    private let engine = AVAudioEngine()
    private let resampler = MonoResampler()
    /// Whether macOS voice processing (echo cancellation) is on for this capture.
    private(set) var voiceProcessing = false
    /// Set once any sample is above digital silence. A real microphone always picks up some room noise, so a mic
    /// that stays at exactly zero is not delivering audio (seen with voice processing while another app uses the mic).
    private(set) var heardSound = false

    /// The device actually used (nil: the Mac's default input).
    private(set) var deviceUID: String?

    /// `deviceUID`: a microphone from `AudioInputDevice.all()`; when it is not connected, the default input is used.
    func start(_ onSamples: @escaping ([Float]) -> Void, voiceProcessingEnabled: Bool = false,
               deviceUID: String? = nil) throws {
        let input = engine.inputNode
        if let uid = deviceUID, let device = AudioInputDevice.find(uid: uid), let unit = input.audioUnit {
            var id = device.id
            if AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                    &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr {
                self.deviceUID = uid
            }
        }
        if voiceProcessingEnabled {
            // Best-effort: some input devices do not expose it, and recording should still work.
            voiceProcessing = (try? input.setVoiceProcessingEnabled(true)) != nil
        }
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw CaptureError.noMicrophone }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self, resampler] buffer, _ in
            let samples = resampler.convert(buffer)
            if self?.heardSound == false, samples.contains(where: { abs($0) > 1e-6 }) { self?.heardSound = true }
            onSamples(samples)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// The other side of the call: everything the Mac plays (Zoom, Meet, Teams), via a Core Audio process tap (macOS 14.2+).
/// No bot joins the call and no virtual audio driver is needed.
final class SystemAudioCapture {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let resampler = MonoResampler()
    private let queue = DispatchQueue(label: "ai.inferoid.notes.systemaudio", qos: .userInitiated)
    /// Sample rate the incoming call audio is labelled with (and resampled from).
    private(set) var inputRate: Double = 0
    /// The tap's own reported rate, kept for diagnostics.
    private(set) var tapRate: Double = 0
    private let rateLock = NSLock()
    private var firstCallback: Date?
    private var rawFrames = 0

    /// Frames per second actually delivered, measured over at least `window` seconds. The device is clocked by the
    /// hardware, so this is the true rate of the audio whatever the format says. A Bluetooth headset switching to
    /// call mode can drop the real rate (48 → 24 or 16 kHz) while the tap still reports 48 kHz; labelling 24 kHz
    /// audio as 48 kHz halves the call side's clock and plays its voice to the speech model at double speed.
    func measuredRate(window: TimeInterval = 4) -> Double? {
        rateLock.lock(); defer { rateLock.unlock() }
        guard let first = firstCallback else { return nil }
        let seconds = Date().timeIntervalSince(first)
        return seconds >= window ? Double(rawFrames) / seconds : nil
    }

    /// The standard rate closest to a measurement (8 kHz … 96 kHz).
    static func nearestStandardRate(_ measured: Double) -> Double {
        [8_000, 11_025, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000]
            .min { abs($0 - measured) < abs($1 - measured) }!
    }

    /// True when the measured rate is more than `tolerance` away from the rate the audio is labelled with.
    static func rateMismatch(measured: Double, labelled: Double, tolerance: Double = 0.08) -> Bool {
        labelled > 0 && abs(measured - labelled) / labelled > tolerance
    }

    /// The format to read the call audio with: the tap's channel layout at the rate the audio really runs at.
    /// Order of trust: a rate measured from the delivered frames, then the aggregate device's nominal rate
    /// (the device the audio actually comes through), then the tap's reported rate.
    static func effectiveDescription(tap: AudioStreamBasicDescription, deviceRate: Double?,
                                     override: Double?) -> AudioStreamBasicDescription {
        var d = tap
        if let r = override, r > 0 { d.mSampleRate = r }
        else if let r = deviceRate, r > 0 { d.mSampleRate = r }
        return d
    }

    func start(_ onSamples: @escaping ([Float]) -> Void, rateOverride: Double? = nil) throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = "Inferoid"
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw CaptureError.coreAudio("create tap", status) }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, asbd.mSampleRate > 0 else { throw CaptureError.coreAudio("read tap format", status) }
        tapRate = asbd.mSampleRate

        let outputUID = try Self.defaultOutputUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Inferoid Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw CaptureError.coreAudio("create aggregate device", status) }

        var actual = Self.effectiveDescription(tap: asbd, deviceRate: Self.nominalRate(aggregateID), override: rateOverride)
        guard let format = AVAudioFormat(streamDescription: &actual) else {
            throw CaptureError.coreAudio("read tap format", kAudioHardwareUnspecifiedError)
        }
        inputRate = format.sampleRate
        rateLock.lock(); firstCallback = nil; rawFrames = 0; rateLock.unlock()

        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self, resampler] _, input, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            if let self {
                self.rateLock.lock()
                if self.firstCallback == nil { self.firstCallback = Date() } else { self.rawFrames += Int(buffer.frameLength) }
                self.rateLock.unlock()
            }
            onSamples(resampler.convert(buffer))
        }
        guard status == noErr else { throw CaptureError.coreAudio("create IO proc", status) }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw CaptureError.coreAudio("start", status) }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        procID = nil
    }

    /// A device's nominal sample rate, or nil if it can't be read.
    static func nominalRate(_ device: AudioObjectID) -> Double? {
        guard device != kAudioObjectUnknown else { return nil }
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return status == noErr && rate > 0 ? rate : nil
    }

    private static func defaultOutputUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr else { throw CaptureError.coreAudio("find output device", status) }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw CaptureError.coreAudio("read output device id", status) }
        return uid.takeRetainedValue() as String
    }
}

/// Splits a 16 kHz stream into utterances at pauses (energy-based), so each line of the live transcript
/// appears about a second after the speaker stops.
///
/// A frame is speech when it is louder than 3x the background, where the background is the quietest tenth of the
/// last 10 s. (The earlier rule raised its background estimate from every frame below the speech line, quiet speech
/// included, so on a long call the estimate crept up and dropped half the words; its fixed 0.006 floor also missed
/// quiet recordings entirely.)
final class Segmenter {
    static let rate = 16_000
    private let frame = 480                      // 30 ms
    private let maxSamples = 16_000 * 14         // force a line every 14 s of continuous speech
    private var pending: [Float] = []
    private var current: [Float] = []
    private var preroll: [Float] = []
    private var inSpeech = false
    private var silentFrames = 0
    private var speechFrames = 0
    private var seen = 0
    private var start = 0
    static let minSpeech: Float = 0.001          // about -60 dBFS: below this nothing counts as speech
    private let window = 333                     // 10 s of 30 ms frames for the background estimate
    private var recent: [Float] = []
    private var recentNext = 0
    private(set) var level: Float = 0
    private let onUtterance: ([Float], Double, Double) -> Void   // samples, start s, end s

    init(onUtterance: @escaping ([Float], Double, Double) -> Void) { self.onUtterance = onUtterance }

    func push(_ samples: [Float]) {
        pending.append(contentsOf: samples)
        var offset = 0
        while pending.count - offset >= frame {
            process(pending[offset ..< offset + frame])
            offset += frame
        }
        pending.removeFirst(offset)
    }

    func flush() {
        if inSpeech, speechFrames >= 8 {
            onUtterance(current, Double(start) / Double(Self.rate), Double(seen) / Double(Self.rate))
        }
        inSpeech = false; current = []; silentFrames = 0; speechFrames = 0
    }

    private func process(_ f: ArraySlice<Float>) {
        var sum: Float = 0
        for x in f { sum += x * x }
        let rms = (sum / Float(f.count)).squareRoot()
        level = rms
        if recent.count < window { recent.append(rms) } else { recent[recentNext] = rms; recentNext = (recentNext + 1) % window }
        let speech = rms > max(Self.minSpeech, background * 3)
        seen += f.count
        if inSpeech {
            current.append(contentsOf: f)
            if speech { silentFrames = 0; speechFrames += 1 } else { silentFrames += 1 }
            if silentFrames >= 23 || current.count >= maxSamples { flush() }   // ~700 ms pause
        } else {
            preroll.append(contentsOf: f)
            if preroll.count > frame * 8 { preroll.removeFirst(preroll.count - frame * 8) }
            if speech {
                inSpeech = true; speechFrames = 1; silentFrames = 0
                start = seen - preroll.count
                current = preroll; preroll = []
            }
        }
    }

    /// The quietest tenth of the last 10 s (the pauses between words and speakers).
    var background: Float {
        guard !recent.isEmpty else { return 0 }
        return recent.sorted()[recent.count / 10]
    }
}

/// Health of one capture channel, updated on its audio queue and read by the recorder once a second.
/// A live channel delivers callbacks continuously (silence included); a real microphone is never exactly zero.
final class ChannelStats {
    struct Snapshot { var lastCallback: Date; var lastSound: Date; var firstSample: Date?; var total: Int }
    private let lock = NSLock()
    private var s: Snapshot

    init() { let now = Date(); s = Snapshot(lastCallback: now, lastSound: now, firstSample: nil, total: 0) }

    func record(_ samples: [Float]) {
        let now = Date()
        let sound = samples.contains { abs($0) > 1e-6 }
        lock.lock(); defer { lock.unlock() }
        s.lastCallback = now
        if sound { s.lastSound = now }
        if s.firstSample == nil { s.firstSample = now }
        s.total += samples.count
    }

    /// After a restart: give the new capture a fresh grace period (the sample total is kept for gap padding).
    func restarted() {
        let now = Date()
        lock.lock(); defer { lock.unlock() }
        s.lastCallback = now; s.lastSound = now
    }

    var snapshot: Snapshot { lock.lock(); defer { lock.unlock() }; return s }

    /// Seconds of audio a channel is behind the clock (negative: ahead).
    static func lagSeconds(_ s: Snapshot, now: Date, rate: Int = Segmenter.rate) -> Double {
        guard let first = s.firstSample else { return 0 }
        return now.timeIntervalSince(first) - Double(s.total) / Double(rate)
    }

    /// Audio seconds received per clock second while the channel ran (1.0 = in step); nil before 5 s of audio.
    static func clockRatio(_ s: Snapshot, rate: Int = Segmenter.rate) -> Double? {
        guard let first = s.firstSample else { return nil }
        let clock = s.lastCallback.timeIntervalSince(first)
        return clock >= 5 ? Double(s.total) / Double(rate) / clock : nil
    }
}

/// Calls back when the default input or output device changes (AirPods connect or disconnect, a USB mic is
/// plugged in, the user picks another device). Listeners are removed when this object is released.
final class AudioDeviceWatcher {
    enum Change { case input, output }
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let queue = DispatchQueue(label: "ai.inferoid.notes.devices")

    init(_ onChange: @escaping (Change) -> Void) {
        for (selector, change) in [(kAudioHardwarePropertyDefaultInputDevice, Change.input),
                                   (kAudioHardwarePropertyDefaultSystemOutputDevice, .output),
                                   (kAudioHardwarePropertyDefaultOutputDevice, .output)] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { _, _ in onChange(change) }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr {
                listeners.append((address, block))
            }
        }
    }

    deinit {
        for (address, block) in listeners {
            var a = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block)
        }
    }
}
