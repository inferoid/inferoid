import AppKit
import AVFoundation
import Foundation
import Network
import SwiftUI

@MainActor
public final class Recorder: ObservableObject {
    public static let shared = Recorder()

    @Published public var isRecording = false
    @Published var isWriting = false
    @Published var status = "Ready"
    @Published var error: String?
    @Published var lines: [Line] = []
    @Published var notes: Notes?
    @Published var notesInfo = ""
    @Published private(set) var attendeeNames: [String] = []
    /// Transcript label for the other side: the one guest's name, or "Them".
    @Published private(set) var otherLabel = "Them"
    /// The notes as the user edited them after the meeting (Markdown); nil until they edit.
    @Published var editedNotes: String?
    private var attendeeEmails: [String] = []
    @Published var elapsed: TimeInterval = 0
    @Published var levelMe: Float = 0
    @Published var levelThem: Float = 0
    @Published var online = true
    @Published var privateMode = PrivateMode.isEnabled
    @Published var models: [String] = []
    @Published var model: String { didSet { UserDefaults.standard.set(model, forKey: "model") } }
    @Published var template: Template { didSet { UserDefaults.standard.set(template.rawValue, forKey: "template") } }
    @Published var savedFolder: URL?
    /// The meeting whose notes the feedback bar is asking about (nil: no bar).
    @Published var feedbackFor: URL?
    /// The model menu shows only the Inferoid notes model unless this is on.
    @Published var showAllModels = UserDefaults.standard.bool(forKey: "showAllModels") {
        didSet {
            UserDefaults.standard.set(showAllModels, forKey: "showAllModels")
            if !showAllModels, let m = ModelManager.shared.managedModel { model = m }
        }
    }

    var visibleModels: [String] {
        if !showAllModels, let m = ModelManager.shared.managedModel { return [m] }
        return models.isEmpty ? [model] : models
    }

    let transcriber = Transcriber()
    private var mic: MicCapture?
    private var system: SystemAudioCapture?
    private var segMe: Segmenter?
    private var segThem: Segmenter?
    private let meQueue = DispatchQueue(label: "ai.inferoid.notes.me")
    private let themQueue = DispatchQueue(label: "ai.inferoid.notes.them")
    private var pending: [Task<Void, Never>] = []
    private var started = Date()
    private var privateModeAtStart = false
    private var timer: Timer?
    private var prefillTimer: Timer?
    private var prefillBusy = false
    private var prefilledLines = 0
    private let monitor = NWPathMonitor()
    // Reliability: crash-safe audio journal and per-channel health (see RecordingJournal, ChannelStats).
    private var journal: RecordingJournal?
    private var statsMe = ChannelStats()
    private var statsThem = ChannelStats()
    private var pushMe: (([Float]) -> Void)?
    private var pushThem: (([Float]) -> Void)?
    private var lastRestart: [RecordingJournal.Channel: Date] = [:]
    private var restartsInARow: [RecordingJournal.Channel: Int] = [:]
    private var healthMessage: String?
    private var deviceWatcher: AudioDeviceWatcher?
    private var wakeObserver: NSObjectProtocol?
    private var ticks = 0
    // Transcript timing: the call side's real sample rate (when it differs from what the tap reports), gap padding
    // and a per-meeting report saved in meta.json so timing problems can be diagnosed from a saved meeting.
    private var themRateOverride: Double?
    private var rateFixes = 0
    private var lastDriftPad: [RecordingJournal.Channel: Date] = [:]
    private var paddedSeconds: [RecordingJournal.Channel: Double] = [:]
    private var audioReport: [String: Any]?
    /// Meetings that were interrupted (crash, force quit, power loss) and can be recovered from their audio.
    @Published var pendingRecoveries: [RecordingJournal.Pending] = []

    public init() {
        let saved = UserDefaults.standard.string(forKey: "model")
        model = (UserDefaults.standard.bool(forKey: "showAllModels") ? saved : nil) ?? NotesConfig.defaultModel ?? saved ?? "gemma4:e4b"
        template = Template(rawValue: UserDefaults.standard.string(forKey: "template") ?? "") ?? .general
        monitor.pathUpdateHandler = { path in
            Task { @MainActor in Recorder.shared.online = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "ai.inferoid.notes.net"))
        meetings = Brain.load()
        // Quitting mid-meeting: flush the audio journal before the vault detaches; it is offered for recovery next time.
        Vault.willClose.append { MainActor.assumeIsolated { Recorder.shared.journal?.close() } }
        Task { await refreshModels(); await prepare() }
        Task.detached { await FeedbackSender.flush() }  // ratings saved while offline
    }

    func refreshModels() async {
        models = await Summarizer.models()
        if !models.isEmpty, !models.contains(model) { model = models[0] }
    }

    func prepare() async {
        if await transcriber.isReady { return }
        status = "Loading the speech model…"
        do {
            try await transcriber.load()
            status = "Ready"
        } catch {
            status = "Speech model failed to load"
            self.error = error.localizedDescription
        }
    }

    func toggle() { Task { isRecording ? await stop() : await start() } }

    func setPrivateMode(_ enabled: Bool) {
        privateMode = enabled
        PrivateMode.setEnabled(enabled)
    }

    func start() async {
        guard !isRecording, !isWriting else { return }
        if let lock = InferoidExtensions.lock { error = lock.message; status = lock.message; return }
        error = nil
        await prepare()
        guard await transcriber.isReady else { return }
        lines = []; notes = nil; editedNotes = nil; notesInfo = ""; savedFolder = nil; feedbackFor = nil; elapsed = 0
        started = Date()
        privateModeAtStart = PrivateMode.isEnabled
        let calendarContext = await MeetingCalendar.currentContext(at: started)
        attendeeNames = calendarContext.attendeeNames
        attendeeEmails = calendarContext.attendeeEmails

        let me = Segmenter { [weak self] samples, start, end in self?.utterance("Me", samples, start, end) }
        let otherSpeaker = calendarContext.otherParticipant ?? "Them"
        otherLabel = otherSpeaker
        // The label is looked up when each line is transcribed, so renaming people mid-call applies from then on.
        let them = Segmenter { [weak self] samples, start, end in self?.utterance("Them", samples, start, end) }
        segMe = me; segThem = them

        let journal = try? RecordingJournal(manifest: .init(started: started, template: template.rawValue, model: model,
                                                             attendees: attendeeNames, otherSpeaker: otherSpeaker))
        self.journal = journal
        let statsMe = ChannelStats(), statsThem = ChannelStats()
        self.statsMe = statsMe; self.statsThem = statsThem
        lastRestart = [:]; restartsInARow = [:]; healthMessage = nil
        themRateOverride = nil; rateFixes = 0; lastDriftPad = [:]; paddedSeconds = [:]; audioReport = nil
        let pushMe: ([Float]) -> Void = { [meQueue] samples in
            meQueue.async { statsMe.record(samples); journal?.append(samples, to: .me); me.push(samples) }
        }
        let pushThem: ([Float]) -> Void = { [themQueue] samples in
            themQueue.async { statsThem.record(samples); journal?.append(samples, to: .them); them.push(samples) }
        }
        self.pushMe = pushMe; self.pushThem = pushThem

        var problems: [String] = []
        if await AVCaptureDevice.requestAccess(for: .audio) {
            // Another app may have moved the Mac's input since the mic was picked (screen-mirroring tools do this):
            // put the picked one back so the call app hears it too.
            if let uid = Prefs.shared.micDeviceUID, let device = AudioInputDevice.find(uid: uid),
               AudioInputDevice.systemDefault()?.uid != uid {
                device.makeSystemDefault()
            }
            let capture = MicCapture()
            do {
                try capture.start(pushMe, voiceProcessingEnabled: Prefs.shared.voiceProcessingEnabled,
                                  deviceUID: Prefs.shared.micDeviceUID)
                mic = capture
                if capture.voiceProcessing { fallBackIfSilent(capture, pushMe) }
            } catch { problems.append("Microphone: \(error.localizedDescription)") }
        } else {
            problems.append("Microphone access is off. Turn it on in System Settings > Privacy & Security > Microphone.")
        }
        let tap = SystemAudioCapture()
        do {
            try tap.start(pushThem)
            system = tap
        } catch {
            problems.append("Call audio: \(error.localizedDescription) Allow it in System Settings > Privacy & Security > Screen & System Audio Recording.")
        }
        if mic == nil && system == nil {
            error = problems.joined(separator: "\n")
            journal?.discard(); self.journal = nil
            return
        }
        if !problems.isEmpty { error = problems.joined(separator: "\n") }
        isRecording = true
        status = "Recording"
        deviceWatcher = AudioDeviceWatcher { change in
            Task { @MainActor in
                let r = Recorder.shared
                if change == .input { r.restart(.me, reason: "switched to another microphone") }
                else { r.themRateOverride = nil; r.restart(.them, reason: "switched to another speaker or headset") }
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                          object: nil, queue: .main) { _ in
            Task { @MainActor in
                Recorder.shared.restart(.me, reason: "paused while the Mac slept")
                Recorder.shared.restart(.them, reason: "paused while the Mac slept")
            }
        }
        prefilledLines = 0
        // Read the transcript into the model every 45 s during the meeting, so notes start right after hang-up.
        prefillTimer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { _ in
            Task { @MainActor in await Recorder.shared.prefillNow() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            Task { @MainActor in
                let r = Recorder.shared
                r.elapsed = Date().timeIntervalSince(r.started)
                r.levelMe = r.segMe?.level ?? 0
                r.levelThem = r.segThem?.level ?? 0
                r.ticks += 1
                if r.ticks % 10 == 0 { r.checkHealth() }
            }
        }
    }

    /// Once a second while recording: restart a channel that stopped delivering audio, or a microphone that gives
    /// only digital silence (a quiet room is never exactly zero). Call audio is legitimately all zeros when nothing
    /// plays, so only stalled callbacks count for it.
    func checkHealth() {
        guard isRecording else { return }
        let now = Date()
        if mic != nil {
            let s = statsMe.snapshot
            if now.timeIntervalSince(s.lastCallback) > 3 {
                restart(.me, reason: "stopped sending audio")
            } else if s.total > RecordingJournal.rate * 3, now.timeIntervalSince(s.lastSound) > 5,
                      (restartsInARow[.me] ?? 0) < 3 {
                if let silent = currentMic(), silent.isVirtual, let builtIn = AudioInputDevice.builtIn() {
                    // A virtual device (screen mirroring, webcam app) took over the input: move to the real mic.
                    switchMicrophone(to: builtIn.uid)
                    let note = "\(silent.name) gave no sound; switched to \(builtIn.name)."
                    error = note; healthMessage = note
                } else {
                    restart(.me, reason: "gave only silence")
                }
            }
        }
        if system != nil, now.timeIntervalSince(statsThem.snapshot.lastCallback) > 3 {
            restart(.them, reason: "stopped sending audio")
        }
        // Call audio arriving at a different rate than it is labelled (a headset switching to call mode): reopen it
        // at the measured rate. Otherwise the call side's clock runs slow and its voice reaches the speech model sped up.
        if let s = system, rateFixes < 3, let measured = s.measuredRate(),
           SystemAudioCapture.rateMismatch(measured: measured, labelled: s.inputRate) {
            themRateOverride = SystemAudioCapture.nearestStandardRate(measured)
            rateFixes += 1
            lastRestart[.them] = nil   // a wrong rate is fixed now, even right after another restart
            restart(.them, reason: "sent audio at \(Int(measured)) Hz, not \(Int(s.inputRate)) Hz")
        }
        // Any channel more than 2 s behind the clock (short stalls the restart check doesn't catch): fill with silence
        // so both sides stay in step in the transcript.
        for channel in [RecordingJournal.Channel.me, .them] {
            let live = channel == .me ? mic != nil : system != nil
            guard live, let push = channel == .me ? pushMe : pushThem else { continue }
            if let last = lastRestart[channel], now.timeIntervalSince(last) < 3 { continue }
            if let last = lastDriftPad[channel], now.timeIntervalSince(last) < 3 { continue }
            let stats = channel == .me ? statsMe : statsThem
            if ChannelStats.lagSeconds(stats.snapshot, now: now) > 2 {
                paddedSeconds[channel, default: 0] += padGap(stats, push)
                lastDriftPad[channel] = now
            }
        }
        // Healthy again for 30 s: forget earlier restarts and clear the notice.
        for channel in [RecordingJournal.Channel.me, .them] {
            if let last = lastRestart[channel], now.timeIntervalSince(last) > 30 { restartsInARow[channel] = 0 }
        }
        if let note = healthMessage, error == note,
           lastRestart.values.allSatisfy({ now.timeIntervalSince($0) > 30 }) {
            error = nil; healthMessage = nil
        }
    }

    /// Stops and reopens one channel (at most every 5 s). The gap is filled with silence so transcript times stay
    /// in step with the clock and with the other channel.
    func restart(_ channel: RecordingJournal.Channel, reason: String) {
        guard isRecording else { return }
        let now = Date()
        if let last = lastRestart[channel], now.timeIntervalSince(last) < 5 { return }
        lastRestart[channel] = now
        let attempts = (restartsInARow[channel] ?? 0) + 1
        restartsInARow[channel] = attempts
        let label = channel == .me ? "Microphone" : "Call audio"
        let stats = channel == .me ? statsMe : statsThem
        guard let push = channel == .me ? pushMe : pushThem else { return }
        paddedSeconds[channel, default: 0] += padGap(stats, push)
        do {
            switch channel {
            case .me:
                mic?.stop()
                let fresh = MicCapture()
                try fresh.start(push, voiceProcessingEnabled: false,   // a restart means trouble: keep it simple
                                deviceUID: Prefs.shared.micDeviceUID)
                mic = fresh
            case .them:
                system?.stop()
                let fresh = SystemAudioCapture()
                try fresh.start(push, rateOverride: themRateOverride)
                system = fresh
            }
            stats.restarted()
            let note = attempts >= 3
                ? "\(label) keeps dropping (\(reason)). Check it in System Settings > Sound."
                : "\(label) \(reason); reconnected."
            error = note; healthMessage = note
        } catch {
            if channel == .me { mic = nil } else { system = nil }
            let note = "\(label) \(reason) and could not reconnect: \(error.localizedDescription)"
            self.error = note; healthMessage = nil
        }
    }

    /// Switches the microphone (nil = the Mac's default input). Saved for later meetings; during a meeting the mic
    /// side reopens on the new device right away and the gap is filled with silence.
    func switchMicrophone(to uid: String?) {
        Prefs.shared.micDeviceUID = uid
        // Switch it for the whole Mac too, so Zoom/Meet (set to "Same as System") use the same microphone.
        if let uid, let device = AudioInputDevice.find(uid: uid) { device.makeSystemDefault() }
        guard isRecording, let push = pushMe else { return }
        paddedSeconds[.me, default: 0] += padGap(statsMe, push)
        mic?.stop()
        let fresh = MicCapture()
        do {
            try fresh.start(push, voiceProcessingEnabled: false, deviceUID: uid)
            mic = fresh
            statsMe.restarted()
            restartsInARow[.me] = 0; lastRestart[.me] = Date()
            if error == healthMessage { error = nil }
            healthMessage = nil
        } catch {
            mic = nil
            self.error = "Could not switch the microphone: \(error.localizedDescription)"
        }
    }

    /// The microphone in use: the one picked in the app if connected, otherwise the Mac's input.
    private func currentMic() -> AudioInputDevice? {
        Prefs.shared.micDeviceUID.flatMap(AudioInputDevice.find(uid:)) ?? AudioInputDevice.systemDefault()
    }

    /// Pushes silence for the time a channel is behind the clock. Returns the seconds padded.
    @discardableResult
    private func padGap(_ stats: ChannelStats, _ push: ([Float]) -> Void) -> Double {
        let s = stats.snapshot
        guard let first = s.firstSample else { return 0 }
        var missing = Int(Date().timeIntervalSince(first) * Double(RecordingJournal.rate)) - s.total
        guard missing > RecordingJournal.rate / 2 else { return 0 }
        missing = min(missing, RecordingJournal.rate * 3600)
        let seconds = Double(missing) / Double(RecordingJournal.rate)
        while missing > 0 {
            let n = min(missing, RecordingJournal.rate)
            push([Float](repeating: 0, count: n))
            missing -= n
        }
        return seconds
    }

    /// Timing health of the meeting just recorded, saved in meta.json: audio seconds per clock second for each side
    /// (1.0 = in step), silence padded, and the call side's tap / labelled / measured sample rates.
    private func makeAudioReport() -> [String: Any] {
        var r: [String: Any] = ["rate_fixes": rateFixes]
        for (channel, stats) in [(RecordingJournal.Channel.me, statsMe), (.them, statsThem)] {
            let key = channel == .me ? "me" : "them"
            if let ratio = ChannelStats.clockRatio(stats.snapshot) { r["\(key)_clock_ratio"] = (ratio * 1000).rounded() / 1000 }
            r["\(key)_padded_s"] = ((paddedSeconds[channel] ?? 0) * 10).rounded() / 10
        }
        if let s = system {
            r["them_tap_rate"] = s.tapRate
            r["them_input_rate"] = s.inputRate
            if let m = s.measuredRate(window: 1) { r["them_measured_rate"] = m.rounded() }
        }
        return r
    }

    /// Voice processing can deliver pure silence (for example while another app also uses it on the same mic).
    /// After 3 s of digital silence, restart the microphone without it.
    private func fallBackIfSilent(_ capture: MicCapture, _ pushMe: @escaping ([Float]) -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard isRecording, mic === capture, !capture.heardSound else { return }
            capture.stop()
            let plain = MicCapture()
            do {
                try plain.start(pushMe, voiceProcessingEnabled: false, deviceUID: Prefs.shared.micDeviceUID)
                mic = plain
                error = "The echo filter gave silence on this microphone, so Inferoid turned it off for this meeting."
            } catch {
                mic = nil
                self.error = "Microphone: \(error.localizedDescription)"
            }
        }
    }

    nonisolated private func utterance(_ speaker: String, _ samples: [Float], _ start: Double, _ end: Double) {
        Task { @MainActor in
            let task = Task {
                guard let text = try? await self.transcriber.transcribe(samples), !text.isEmpty else { return }
                let line = Line(speaker: speaker == "Me" ? "Me" : self.otherLabel, start: start, end: end, text: text)
                let index = self.lines.firstIndex { $0.start > start } ?? self.lines.endIndex
                self.lines.insert(line, at: index)
                self.lines = TranscriptDeduper.deduplicated(self.lines)
            }
            self.pending.append(task)
        }
    }

    func prefillNow() async {
        guard isRecording, !prefillBusy, lines.count > prefilledLines else { return }
        prefillBusy = true
        let count = lines.count
        do { try await ModelManager.shared.ensure(model) } catch { prefillBusy = false; return }
        await Summarizer.prefill(transcript: transcriptText(lines), template: template, model: model,
                                 attendeeNames: attendeeNames, instructions: Prefs.instructionsNow,
                                 meName: ChatStore.shared.userDisplayName, glossary: Prefs.glossaryNow)
        prefilledLines = count
        prefillBusy = false
    }

    func stop() async {
        guard isRecording else { return }
        timer?.invalidate(); timer = nil
        prefillTimer?.invalidate(); prefillTimer = nil
        audioReport = makeAudioReport()
        mic?.stop(); system?.stop(); mic = nil; system = nil
        deviceWatcher = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil; pushMe = nil; pushThem = nil
        isRecording = false
        levelMe = 0; levelThem = 0
        let me = segMe, them = segThem
        await withCheckedContinuation { c in meQueue.async { me?.flush(); c.resume() } }
        await withCheckedContinuation { c in themQueue.async { them?.flush(); c.resume() } }
        try? await Task.sleep(nanoseconds: 100_000_000)
        for task in pending { await task.value }
        pending = []
        journal?.close()
        await writeNotes()
        // The journal is only deleted once the transcript is safely saved; otherwise it stays for recovery.
        if savedFolder != nil { journal?.discard() }
        journal = nil
        refreshRecoveries()
    }

    // MARK: - Recovery of interrupted meetings

    func refreshRecoveries() {
        pendingRecoveries = RecordingJournal.pending(excluding: journal?.folder)
    }

    func discardRecovery(_ p: RecordingJournal.Pending) {
        try? FileManager.default.removeItem(at: p.folder)
        refreshRecoveries()
    }

    /// Re-transcribes an interrupted meeting from its saved audio, then writes and saves notes as usual.
    func recover(_ p: RecordingJournal.Pending) async {
        guard !isRecording, !isWriting else { return }
        await prepare()
        guard await transcriber.isReady else { return }
        error = nil; notes = nil; notesInfo = ""; savedFolder = nil; feedbackFor = nil
        audioReport = nil   // the report belongs to a live recording, not to audio recovered later
        isWriting = true
        var recovered: [Line] = []
        let total = max(1, p.seconds)
        do {
            for (channel, speaker) in [(RecordingJournal.Channel.me, "Me"), (.them, p.manifest.otherSpeaker)] {
                let found = UtteranceBox()
                let seg = Segmenter { samples, start, end in found.items.append((samples, start, end)) }
                var done = 0.0
                func drain() async {
                    for (samples, start, end) in found.items {
                        if let text = try? await transcriber.transcribe(samples), !text.isEmpty {
                            recovered.append(Line(speaker: speaker, start: start, end: end, text: text))
                        }
                    }
                    found.items.removeAll()
                }
                try await RecordingJournal.read(p.folder, channel) { chunk in
                    seg.push(chunk)
                    done += Double(chunk.count) / Double(RecordingJournal.rate)
                    status = String(format: "Recovering the interrupted meeting… %@ %.0f%%",
                                    channel == .me ? "your side" : "the call", 100 * min(1, done / total))
                    await drain()
                }
                seg.flush()
                await drain()
            }
        } catch {
            self.error = "Recovery: \(error.localizedDescription)"
        }
        isWriting = false
        lines = TranscriptDeduper.deduplicated(recovered.sorted { $0.start < $1.start })
        started = p.manifest.started
        attendeeNames = p.manifest.attendees
        otherLabel = p.manifest.otherSpeaker
        elapsed = total
        if lines.isEmpty {
            status = "Nothing was said in the interrupted meeting"
            discardRecovery(p)
            return
        }
        await writeNotes()
        if savedFolder != nil { discardRecovery(p) }
    }

    /// The user edited who is in the meeting. Relabels the other side's lines already transcribed, and,
    /// once the meeting is saved, the saved files too.
    func setAttendees(_ names: [String]) {
        let names = Store.cleanNames(names)
        attendeeNames = names
        let label = Store.otherLabel(for: names)
        if label != otherLabel {
            let old = otherLabel
            lines = lines.map { var l = $0; if l.speaker == old { l.speaker = label }; return l }
            otherLabel = label
        }
        if !isRecording, !isWriting, let folder = savedFolder {
            do {
                try Store.setAttendees(names, in: folder, meName: ChatStore.shared.userDisplayName)
                if editedNotes != nil { editedNotes = try? String(contentsOf: folder.appendingPathComponent("notes.md"), encoding: .utf8) }
                reloadMeetings()
            }
            catch { self.error = "Names: \(error.localizedDescription)" }
        }
    }

    func writeNotes() async {
        guard !lines.isEmpty else { status = "Nothing was said"; return }
        if Grounding.wordCount(lines) < Grounding.minWords {
            notes = Grounding.shortNotes(lines)
            notesInfo = "Not enough was said for notes; the transcript is saved."
            status = "Notes ready"
            var shortMeta: [String: Any] = ["template": template.rawValue, "duration_s": Int(elapsed), "short": true,
                                            "privateMode": privateModeAtStart]
            if let audioReport { shortMeta["audio_clock"] = audioReport }
            savedFolder = try? Store.save(started: started, lines: lines, notes: notes, meta: shortMeta,
                                          attendeeNames: attendeeNames)
            if let folder = savedFolder, let brain = try? BrainStore() {
                let startedText = ISO8601DateFormatter().string(from: started)
                try? brain.markSkipped(meetingFolder: folder, startedAt: startedText)
            }
            reloadMeetings()
            return
        }
        isWriting = true
        notes = nil
        status = "Writing notes on this Mac…"
        let writeStarted = Date()
        var meta: [String: Any] = ["model": model, "template": template.rawValue,
                                   "duration_s": Int(elapsed), "speech_model": "parakeet-tdt-0.6b-v2",
                                   "notes_prompt": NotesPrompt.for(model: model).version,
                                   "privateMode": privateModeAtStart]
        if !attendeeNames.isEmpty { meta["attendees"] = attendeeNames }
        if !attendeeEmails.isEmpty { meta["attendee_emails"] = attendeeEmails }
        if let audioReport { meta["audio_clock"] = audioReport }
        do {
            if ModelManager.shared.manages(model) { status = "Loading the notes model…" }
            try await ModelManager.shared.ensure(model)
            status = "Writing notes on this Mac…"
            let lastShown = Stamp()
            let instructions = Prefs.instructionsNow
            let glossary = Prefs.glossaryNow
            if !glossary.isEmpty { meta["glossary_terms"] = glossary.count }
            if !instructions.isEmpty { meta["instructions"] = instructions }
            let result = try await Summarizer.run(transcript: transcriptText(lines), template: template, model: model,
                                                  attendeeNames: attendeeNames, instructions: instructions,
                                                  meName: ChatStore.shared.userDisplayName,
                                                  glossary: glossary) { text in
                Task { @MainActor in
                    let r = Recorder.shared
                    guard r.isWriting, Date().timeIntervalSince(lastShown.date) > 0.15, let partial = partialNotes(text) else { return }
                    lastShown.date = Date()
                    r.notes = partial
                }
            }
            let (checked, dropped) = Grounding.check(result.notes, transcript: transcriptText(lines),
                                                     attendees: attendeeNames + glossary)
            notes = checked
            notesInfo = String(format: "Written by %@ on this Mac in %.0f s", Summarizer.displayName(model), result.seconds)
            if dropped > 0 {
                notesInfo += " · removed \(dropped) point\(dropped == 1 ? "" : "s") naming things not in the transcript"
                meta["grounding_dropped"] = dropped
            }
            meta["notes_seconds"] = result.seconds
            meta["seconds_after_stop"] = Date().timeIntervalSince(writeStarted)
            meta["prompt_tokens"] = result.promptTokens
            meta["output_tokens"] = result.outputTokens
            status = "Notes ready"
        } catch {
            self.error = "Notes: \(error.localizedDescription)"
            status = "Transcript saved; notes failed"
        }
        savedFolder = try? Store.save(started: started, lines: lines, notes: notes, meta: meta, attendeeNames: attendeeNames)
        // The model writes "Me" and "Them" as the transcript labels them: put the names in.
        if let folder = savedFolder, notes != nil, !attendeeNames.isEmpty || !ChatStore.shared.userDisplayName.isEmpty {
            _ = try? Store.setAttendees(attendeeNames, in: folder, meName: ChatStore.shared.userDisplayName)
        }
        if notes != nil, Prefs.shared.askFeedback { feedbackFor = savedFolder }
        reloadMeetings()
        isWriting = false
        if notes != nil, let folder = savedFolder { InferoidExtensions.meetingSaved(folder: folder) }
        // Feed the Brain after the notes are on screen, reusing the notes model while it is still loaded.
        if let folder = savedFolder, let brain = try? BrainStore() {
            let model = model
            Task { @MainActor in
                _ = await BrainExtraction.process(folder: folder, model: model, store: brain)
                ModelManager.shared.idle()
            }
        } else {
            ModelManager.shared.idle()
        }
    }

    // MARK: - Ask (private brain)

    @Published var askQuery = ""
    @Published var askAnswer = ""
    @Published var askSources: [SourceHit] = []
    @Published var askBusy = false
    @Published public internal(set) var meetings: [Meeting] = []
    @Published var brainBackfillProgress: Double?
    @Published var brainBackfillStatus = ""

    public func reloadMeetings() { meetings = Brain.load() }

    func canDeleteMeeting(_ meeting: Meeting) -> Bool {
        guard !isRecording else { return false }
        if isWriting, let savedFolder { return savedFolder.standardizedFileURL != meeting.folder.standardizedFileURL }
        return true
    }

    /// Saves the per-meeting Brain choice. Turning it off also removes the meeting's current graph data; turning it
    /// back on starts a fresh extraction from its transcript.
    @discardableResult
    func setIncludeInBrain(_ included: Bool, for meeting: Meeting) -> Bool {
        do {
            let brain = try BrainStore()
            if included {
                try Store.setIncludeInBrain(true, in: meeting.folder)
                let model = model
                Task { @MainActor [weak self] in
                    guard let self, !self.isRecording, !self.isWriting else { return }
                    _ = try? await ModelManager.shared.ensure(model)
                    _ = await BrainExtraction.process(folder: meeting.folder, model: model, store: brain)
                    ModelManager.shared.idle()
                    self.reloadMeetings()
                }
            } else {
                try brain.removeMeetingData(meetingFolder: meeting.folder)
                try Store.setIncludeInBrain(false, in: meeting.folder)
                reloadMeetings()
            }
            return true
        } catch {
            self.error = "Brain setting: \(error.localizedDescription)"
            return false
        }
    }

    func deleteMeeting(_ meeting: Meeting) throws {
        guard canDeleteMeeting(meeting) else {
            throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "This meeting is still being recorded."])
        }
        try FileManager.default.trashItem(at: meeting.folder, resultingItemURL: nil)
        let brain = try BrainStore()
        try brain.removeMeetingData(meetingFolder: meeting.folder)
        if savedFolder?.standardizedFileURL == meeting.folder.standardizedFileURL { savedFolder = nil }
        reloadMeetings()
    }

    /// Runs the one-at-a-time brain backfill after the caller has opened the vault. The notes model is loaded once
    /// and reused by every extraction request; cancelling the task stops before the next meeting.
    func backfillBrain() async {
        guard !isRecording, !isWriting, let brain = try? BrainStore() else { return }
        let total = max(1, Brain.load(root: InferoidPaths.documents).count)
        var completed = 0
        brainBackfillProgress = 0
        brainBackfillStatus = "Preparing past meetings…"
        do {
            try await ModelManager.shared.ensure(model)
            await BrainBackfill.run(model: model, store: brain) { [weak self] result in
                completed += 1
                Task { @MainActor in
                    guard let self else { return }
                    self.brainBackfillProgress = min(1, Double(completed) / Double(total))
                    switch result {
                    case .failed: self.brainBackfillStatus = "Skipped record \(completed) of \(total)"
                    default: self.brainBackfillStatus = "Reading record \(completed) of \(total)…"
                    }
                }
            }
            if Task.isCancelled {
                ModelManager.shared.idle()
                brainBackfillProgress = nil
                brainBackfillStatus = "Brain build cancelled."
                return
            }
            ModelManager.shared.idle()
            brainBackfillProgress = nil
            brainBackfillStatus = "Brain built from past meetings."
        } catch {
            self.error = "Brain backfill: \(error.localizedDescription)"
            brainBackfillProgress = nil
            brainBackfillStatus = ""
        }
    }

    var searchHits: [SourceHit] {
        Brain.searchSources(askQuery, in: SourceRegistry.documents(meetings: meetings, projects: ProjectStore.shared.projects))
    }

    func ask() {
        let question = askQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !askBusy, !isWriting else { return }
        askBusy = true; askAnswer = ""; askSources = []; error = nil
        Task {
            do {
                if ModelManager.shared.manages(model) { askAnswer = "Loading the notes model…" }
                try await ModelManager.shared.ensure(model)
                askAnswer = ""
                let r = try await Brain.ask(question, model: model, meetings: meetings, projects: ProjectStore.shared.projects) { text in
                    Task { @MainActor in Recorder.shared.askAnswer = text }
                }
                askAnswer = r.answer; askSources = r.sources
            } catch {
                askAnswer = ""
                self.error = "Ask: \(error.localizedDescription)"
            }
            ModelManager.shared.idle()
            askBusy = false
        }
    }
}

/// A mutable timestamp shared with the streaming callback.
final class Stamp: @unchecked Sendable { var date = Date.distantPast }

/// Collects utterances from a Segmenter during recovery.
private final class UtteranceBox { var items: [([Float], Double, Double)] = [] }
