import AppKit
import Foundation
import SwiftUI

// MARK: - Note template (presentation only)

/// The sections the notes model always writes. The template changes how they are shown, named and ordered;
/// it never changes what the model is asked to write, so it cannot break the model.
enum NoteSection: String, CaseIterable, Codable, Identifiable {
    case summary, topics, keyPoints, decisions, actionItems, openQuestions
    var id: String { rawValue }
    var defaultName: String {
        switch self {
        case .summary: return "Summary"
        case .topics: return "Topics"
        case .keyPoints: return "Key points"
        case .decisions: return "Decisions"
        case .actionItems: return "Action items"
        case .openQuestions: return "Open questions"
        }
    }
}

struct NoteLayout: Codable, Equatable {
    var order: [NoteSection] = NoteSection.allCases
    var hidden: Set<NoteSection> = []
    var names: [String: String] = [:]

    static let standard = NoteLayout()

    func name(_ s: NoteSection) -> String {
        let custom = names[s.rawValue]?.trimmingCharacters(in: .whitespaces) ?? ""
        return custom.isEmpty ? s.defaultName : custom
    }

    /// Sections to show, in order. A section added in a later app version goes after the section it follows
    /// by default, so a saved layout gets topics under the summary, not at the end.
    var visible: [NoteSection] {
        var all = order
        for (i, s) in NoteSection.allCases.enumerated() where !all.contains(s) {
            let before = NoteSection.allCases[..<i].last { all.contains($0) }
            all.insert(s, at: before.flatMap { all.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
        }
        return all.filter { !hidden.contains($0) }
    }

    /// The saved layout (readable from any thread).
    static var current: NoteLayout {
        guard let data = UserDefaults.standard.data(forKey: "noteLayout"),
              let layout = try? JSONDecoder().decode(NoteLayout.self, from: data) else { return .standard }
        return layout
    }
}

// MARK: - Preferences

@MainActor
final class Prefs: ObservableObject {
    static let shared = Prefs()
    nonisolated static let instructionsLimit = 300

    /// Kept in the encrypted vault (they can be personal), not in macOS preferences.
    nonisolated static var instructionsFile: URL { InferoidPaths.support.appendingPathComponent("instructions.txt") }
    @Published var instructions = Prefs.loadInstructions() {
        didSet {
            if instructions.count > Prefs.instructionsLimit { instructions = String(instructions.prefix(Prefs.instructionsLimit)) }
            try? FileManager.default.createDirectory(at: InferoidPaths.support, withIntermediateDirectories: true)
            try? instructions.write(to: Prefs.instructionsFile, atomically: true, encoding: .utf8)
        }
    }

    /// Reads the instructions from the vault; moves any older copy out of macOS preferences on first use.
    nonisolated static func loadInstructions() -> String {
        if let text = try? String(contentsOf: instructionsFile, encoding: .utf8) { return text }
        guard let old = UserDefaults.standard.string(forKey: "instructions") else { return "" }
        try? FileManager.default.createDirectory(at: InferoidPaths.support, withIntermediateDirectories: true)
        if (try? old.write(to: instructionsFile, atomically: true, encoding: .utf8)) != nil {
            UserDefaults.standard.removeObject(forKey: "instructions")
        }
        return old
    }
    /// Names and terms the notes should spell right ("pre-seed", "Acme", a colleague's name). Kept in the vault.
    nonisolated static let glossaryLimit = 600
    nonisolated static var glossaryFile: URL { InferoidPaths.support.appendingPathComponent("glossary.txt") }
    @Published var glossary = (try? String(contentsOf: Prefs.glossaryFile, encoding: .utf8)) ?? "" {
        didSet {
            if glossary.count > Prefs.glossaryLimit { glossary = String(glossary.prefix(Prefs.glossaryLimit)) }
            try? FileManager.default.createDirectory(at: InferoidPaths.support, withIntermediateDirectories: true)
            try? glossary.write(to: Prefs.glossaryFile, atomically: true, encoding: .utf8)
        }
    }

    /// Glossary terms as sent to the model: one per line or comma-separated, trimmed, no repeats.
    nonisolated static var glossaryNow: [String] {
        glossaryTerms((try? String(contentsOf: glossaryFile, encoding: .utf8)) ?? "")
    }

    nonisolated static func glossaryTerms(_ text: String) -> [String] {
        var seen = Set<String>()
        return String(text.prefix(glossaryLimit))
            .split(whereSeparator: { $0.isNewline || $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// The microphone picked in the meeting view (device UID); nil = the Mac's default input.
    @Published var micDeviceUID: String? = UserDefaults.standard.string(forKey: "micDeviceUID") {
        didSet { UserDefaults.standard.set(micDeviceUID, forKey: "micDeviceUID") }
    }

    @Published var layout = NoteLayout.current {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(layout), forKey: "noteLayout") }
    }
    /// The Settings tab to show; "Send Feedback…" in the Help menu opens the Feedback tab.
    @Published var settingsTab = "instructions"
    @Published var askFeedback = UserDefaults.standard.object(forKey: "askFeedback") as? Bool ?? true {
        didSet { UserDefaults.standard.set(askFeedback, forKey: "askFeedback") }
    }
    @Published var voiceProcessingEnabled = UserDefaults.standard.object(forKey: "voiceProcessingEnabled") as? Bool ?? false {
        didSet { UserDefaults.standard.set(voiceProcessingEnabled, forKey: "voiceProcessingEnabled") }
    }

    /// Instructions as sent to the model: one line, trimmed, capped.
    nonisolated static var instructionsNow: String {
        let raw = loadInstructions()
        return String(raw.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces).prefix(instructionsLimit))
    }
}

// MARK: - Feedback

/// What one rating sends. No audio, no transcript, no account or device ID. `notes` only if the user ticked the box.
struct Feedback: Codable {
    var app = "notes"
    var app_version: String
    var model: String
    var template: String
    var rating: String          // "up" or "down"
    var notes_bad = false       // the notes (the model)
    var app_bad = false         // the app (recording, transcript, speakers, crashes)
    var comment = ""
    var notes: Notes?
}

enum FeedbackSender {
    static var endpoint: URL {
        URL(string: UserDefaults.standard.string(forKey: "feedbackURL") ?? "https://console.inferoid.com/forge/api/v1/feedback")!
    }
    static var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev" }
    /// The server keeps at most this many characters of a comment.
    static let commentLimit = 280

    /// A new-issue page on the public repo with the app version filled in. The user reviews and submits it.
    static func githubIssue(comment: String) -> URL {
        let line = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        var c = URLComponents(string: "https://github.com/inferoid/inferoid/issues/new")!
        c.queryItems = [
            URLQueryItem(name: "title", value: line.isEmpty ? "Feedback" : String(line.prefix(80))),
            URLQueryItem(name: "body", value: (line.isEmpty ? "" : line + "\n\n") + "Inferoid \(appVersion), macOS "
                         + ProcessInfo.processInfo.operatingSystemVersionString),
        ]
        return c.url!
    }

    /// Ratings that could not be sent yet (offline, or the server was down). Kept on this Mac until they go out.
    static var outbox: URL {
        let dir = InferoidPaths.support
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("feedback-outbox.jsonl")
    }

    static func pending() -> [Data] {
        guard let text = try? String(contentsOf: outbox, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map { Data($0.utf8) }
    }

    private static func post(_ body: Data) async -> Bool {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return false }
        return (200 ..< 300).contains(status) || status == 400  // 400: the server will never accept it; drop it
    }

    /// Saves the rating next to the meeting, then tries to send it and anything still waiting.
    /// Returns true when everything went out.
    @discardableResult
    static func submit(_ item: Feedback, folder: URL?) async -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(item) else { return false }
        if let folder { try? data.write(to: folder.appendingPathComponent("feedback.json")) }
        var queue = pending()
        queue.append(data)
        return await flush(queue)
    }

    @discardableResult
    static func flush(_ items: [Data]? = nil) async -> Bool {
        let queue = items ?? pending()
        var left: [Data] = []
        for body in queue {
            if !(await post(body)) { left.append(body) }
        }
        let text = left.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
        if left.isEmpty { try? FileManager.default.removeItem(at: outbox) } else { try? (text + "\n").write(to: outbox, atomically: true, encoding: .utf8) }
        return left.isEmpty
    }
}

/// Shown above the notes after a call: thumbs up sends at once; thumbs down asks what went wrong.
struct FeedbackBar: View {
    @EnvironmentObject var rec: Recorder
    @ObservedObject var prefs = Prefs.shared
    @State private var down = false
    @State private var notesBad = false
    @State private var appBad = false
    @State private var comment = ""
    @State private var includeNotes = false
    @State private var stopAsking = false
    @State private var done: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let done {
                Label(done, systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else if !down {
                HStack(spacing: 10) {
                    Text("How were these notes?").font(.body.weight(.medium))
                    Button { send(up: true) } label: { Image(systemName: "hand.thumbsup") }.help("Good notes")
                    Button { down = true } label: { Image(systemName: "hand.thumbsdown") }.help("Something was wrong")
                    Spacer()
                    Button("Don't ask again") { prefs.askFeedback = false; rec.feedbackFor = nil }
                        .buttonStyle(.link).font(.caption)
                    Button { rec.feedbackFor = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Not now")
                }
            } else {
                Text("What went wrong?").font(.body.weight(.medium))
                Toggle("The notes: wrong, missing or made-up points", isOn: $notesBad)
                Toggle("The app: recording, transcript, speakers or a crash", isOn: $appBad)
                TextField("One line about it (optional)", text: $comment).textFieldStyle(.roundedBorder)
                Toggle("Include these notes so we can improve the model (the transcript is never sent)", isOn: $includeNotes)
                    .disabled(!notesBad)
                Toggle("Don't ask again", isOn: $stopAsking)
                HStack {
                    Text("Sent: your rating, the boxes you tick and your line\(includeNotes && notesBad ? ", and these notes" : ""). No audio, no transcript, no account.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Report on GitHub") { NSWorkspace.shared.open(githubIssue()) }
                        .help("Opens a pre-filled public issue in your browser. You review it and submit it yourself; your notes are not included.")
                    Button("Skip") { finish(nil) }
                    Button("Send") { send(up: false) }.buttonStyle(.borderedProminent)
                }
            }
        }
        .toggleStyle(.checkbox)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.15)))
    }

    private func send(up: Bool) {
        let item = Feedback(app_version: FeedbackSender.appVersion, model: Summarizer.displayName(rec.model),
                            template: rec.template.rawValue, rating: up ? "up" : "down",
                            notes_bad: !up && notesBad, app_bad: !up && appBad,
                            comment: up ? "" : String(comment.prefix(280)),
                            notes: !up && notesBad && includeNotes ? rec.notes : nil)
        let folder = rec.savedFolder
        done = "Thanks. Sending…"
        Task {
            let sent = await FeedbackSender.submit(item, folder: folder)
            finish(sent ? "Thanks, sent." : "Thanks. Saved on this Mac; it will be sent when Inferoid can be reached.")
        }
    }

    /// A new-issue page on the public repo, filled in from this form. Never includes the notes or transcript.
    private func githubIssue() -> URL {
        var parts: [String] = []
        if notesBad { parts.append("the notes") }
        if appBad { parts.append("the app") }
        let line = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        var c = URLComponents(string: "https://github.com/inferoid/inferoid/issues/new")!
        c.queryItems = [
            URLQueryItem(name: "template", value: "notes-feedback.yml"),
            URLQueryItem(name: "title", value: "Notes feedback: " + (line.isEmpty ? (parts.isEmpty ? "something went wrong" : parts.joined(separator: " and ")) : String(line.prefix(80)))),
            URLQueryItem(name: "version", value: FeedbackSender.appVersion),
            URLQueryItem(name: "model", value: Summarizer.displayName(rec.model)),
            URLQueryItem(name: "meeting_type", value: rec.template.label),
            URLQueryItem(name: "part", value: parts.isEmpty ? "" : parts.joined(separator: " and ")),
            URLQueryItem(name: "details", value: line),
        ]
        return c.url!
    }

    private func finish(_ message: String?) {
        if stopAsking { prefs.askFeedback = false }
        guard let message else { rec.feedbackFor = nil; return }
        done = message
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            rec.feedbackFor = nil
        }
    }
}

// MARK: - Settings window (⌘,)

public struct SettingsView: View {
    @ObservedObject private var prefs = Prefs.shared
    public init() {}

    public var body: some View {
        TabView(selection: $prefs.settingsTab) {
            InstructionsSettings().tabItem { Label("Instructions", systemImage: "text.bubble") }.tag("instructions")
            GlossarySettings().tabItem { Label("Glossary", systemImage: "character.book.closed") }.tag("glossary")
            TemplateSettings().tabItem { Label("Note template", systemImage: "list.bullet.rectangle") }.tag("template")
            AudioSettings().tabItem { Label("Audio", systemImage: "waveform") }.tag("audio")
            FeedbackSettings().tabItem { Label("Feedback", systemImage: "hand.thumbsup") }.tag("feedback")
            PrivacySettings().tabItem { Label("Privacy", systemImage: "lock") }.tag("privacy")
            ResearchSettings().tabItem { Label("Internet", systemImage: "network") }.tag("research")
        }
        .frame(width: 560, height: 460)
    }
}

struct PrivacySettings: View {
    @State private var legacy = Vault.legacyItems
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(Vault.mountPoint != nil ? "Your meetings, chats and app data are encrypted on this Mac."
                                          : "The encrypted vault is not open.", systemImage: "lock.fill")
                .font(.headline)
            Text("They are stored in an AES-256 encrypted disk image whose key is in your Keychain. Copies of that file, Time Machine backups and iCloud never contain readable notes. While Inferoid is open, other apps running as you could read them, like any open file.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Export meetings as Markdown…") { export() }
            Text("For Obsidian or your own backup. The exported copy is not encrypted.")
                .font(.caption).foregroundStyle(.secondary)
            if !legacy.isEmpty {
                Divider()
                Text("Unencrypted copies from before the vault are still on this Mac:")
                ForEach(legacy, id: \.self) { Text($0.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle) }
                Button("Move them to the Trash") {
                    do { try Vault.deleteLegacyCopies(); legacy = Vault.legacyItems; message = "Moved to the Trash. Empty the Trash to remove them for good." }
                    catch { message = error.localizedDescription }
                }
            }
            if let message { Text(message).font(.caption) }
            Spacer()
        }
        .padding(20)
    }

    private func export() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.prompt = "Export here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do { try Vault.exportMeetings(to: folder); message = "Exported to \(folder.path)." }
        catch { message = error.localizedDescription }
    }
}

struct AudioSettings: View {
    @ObservedObject var prefs = Prefs.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Suppress call audio in the microphone", isOn: $prefs.voiceProcessingEnabled)
                .toggleStyle(.checkbox)
            Text("Only needed when the call plays through your speakers instead of headphones. Uses macOS echo cancellation so the other side is less likely to be transcribed as Me. If it gives silence, Inferoid turns it off for that meeting.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(20)
    }
}

struct InstructionsSettings: View {
    @ObservedObject var prefs = Prefs.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Anything your notes should always know or do").font(.headline)
            Text("Added to every meeting's notes. Short facts and focus requests work best, for example: "
                 + "\"I'm Sam from Acme; we sell billing software.\" or \"Always note pricing and dates.\"")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $prefs.instructions)
                .font(.body)
                .frame(minHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
            HStack {
                Label("Experimental. The notes model was trained on a fixed set of meeting types; it may not follow every instruction. "
                      + "It always writes the same sections; change how they look in Note template.",
                      systemImage: "flask")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Text("\(prefs.instructions.count)/\(Prefs.instructionsLimit)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(20)
    }
}

struct GlossarySettings: View {
    @ObservedObject var prefs = Prefs.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Words your notes should spell right").font(.headline)
            Text("Names, companies, products and jargon from your meetings. Speech recognition can mishear them "
                 + "(\"pre C\" for \"pre-seed\"); the notes use your spelling. One per line or separated by commas.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $prefs.glossary)
                .font(.body)
                .frame(minHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.25)))
            HStack {
                Label("Stays on this Mac, in your encrypted vault.", systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(Prefs.glossaryTerms(prefs.glossary).count) terms · \(prefs.glossary.count)/\(Prefs.glossaryLimit)")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(20)
    }
}

struct TemplateSettings: View {
    @EnvironmentObject var rec: Recorder
    @ObservedObject var prefs = Prefs.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Meeting type").font(.headline)
                Spacer()
                Picker("", selection: $rec.template) {
                    ForEach(Template.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            Text("Sections: drag to reorder, rename, or untick to hide. Applies to new notes, copies and saved files.")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(prefs.layout.order) { s in
                    HStack(spacing: 10) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        Toggle("", isOn: shown(s)).labelsHidden().toggleStyle(.checkbox)
                        TextField(s.defaultName, text: name(s)).textFieldStyle(.roundedBorder)
                    }
                }
                .onMove { from, to in prefs.layout.order.move(fromOffsets: from, toOffset: to) }
            }
            .frame(minHeight: 190)
            HStack {
                Button("Add a custom section") {}.disabled(true)
                Text("Needs a model update").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Reset to default") { prefs.layout = .standard }
            }
        }
        .padding(20)
    }

    private func shown(_ s: NoteSection) -> Binding<Bool> {
        Binding(get: { !prefs.layout.hidden.contains(s) },
                set: { on in if on { prefs.layout.hidden.remove(s) } else { prefs.layout.hidden.insert(s) } })
    }

    private func name(_ s: NoteSection) -> Binding<String> {
        Binding(get: { prefs.layout.names[s.rawValue] ?? "" },
                set: { prefs.layout.names[s.rawValue] = String($0.prefix(40)) })
    }
}

struct FeedbackSettings: View {
    @EnvironmentObject var rec: Recorder
    @ObservedObject var prefs = Prefs.shared
    @State private var waiting = FeedbackSender.pending().count
    @State private var sending = false
    @State private var up = false
    @State private var aboutNotes = false
    @State private var aboutApp = false
    @State private var comment = ""
    @State private var sent: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tell us anything").font(.headline)
            HStack {
                Picker("", selection: $up) {
                    Label("Something's wrong", systemImage: "hand.thumbsdown").tag(false)
                    Label("I like it", systemImage: "hand.thumbsup").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 280)
                Toggle("The notes", isOn: $aboutNotes)
                Toggle("The app", isOn: $aboutApp)
            }
            .toggleStyle(.checkbox)
            TextField("What happened, or what would make Inferoid better? (\(FeedbackSender.commentLimit) characters)",
                      text: $comment, axis: .vertical)
                .lineLimit(3...5).textFieldStyle(.roundedBorder)
                .onChange(of: comment) { _, text in
                    if text.count > FeedbackSender.commentLimit { comment = String(text.prefix(FeedbackSender.commentLimit)) }
                }
            HStack {
                Text(sent ?? "Sent: your choice, the boxes you tick and your line. No audio, no transcript, no notes, no account.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Report on GitHub") { NSWorkspace.shared.open(FeedbackSender.githubIssue(comment: comment)) }
                    .help("Opens a pre-filled public issue in your browser. You review it and submit it yourself.")
                Button("Send") { send() }
                    .buttonStyle(.borderedProminent)
                    .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !up)
            }
            Divider()
            Toggle("Ask how the notes were after each call", isOn: $prefs.askFeedback).toggleStyle(.checkbox)
            Text("A thumbs up or down, which part went wrong (the notes or the app) and one optional line. "
                 + "No audio, no transcript, no account. The notes themselves are sent only when you tick that box.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Every rating is also saved next to its meeting as feedback.json.").font(.caption).foregroundStyle(.secondary)
                .onAppear { waiting = FeedbackSender.pending().count }
            if waiting > 0 {
                HStack {
                    Text("\(waiting) rating\(waiting == 1 ? "" : "s") waiting to send").font(.caption)
                    Button(sending ? "Sending…" : "Send now") {
                        sending = true
                        Task {
                            await FeedbackSender.flush()
                            waiting = FeedbackSender.pending().count
                            sending = false
                        }
                    }
                    .disabled(sending)
                }
            }
            Spacer()
        }
        .padding(20)
    }

    private func send() {
        let item = Feedback(app_version: FeedbackSender.appVersion, model: Summarizer.displayName(rec.model),
                            template: "general-feedback", rating: up ? "up" : "down",
                            notes_bad: !up && aboutNotes, app_bad: !up && aboutApp,
                            comment: String(comment.trimmingCharacters(in: .whitespacesAndNewlines).prefix(FeedbackSender.commentLimit)))
        sent = "Sending…"
        Task {
            let ok = await FeedbackSender.submit(item, folder: nil)
            sent = ok ? "Thanks, sent." : "Thanks. Saved on this Mac; it will be sent when Inferoid can be reached."
            if ok { comment = ""; aboutNotes = false; aboutApp = false }
            waiting = FeedbackSender.pending().count
        }
    }
}
