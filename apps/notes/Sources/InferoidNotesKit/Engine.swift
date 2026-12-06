import FluidAudio
import Foundation

/// On-device speech-to-text: NVIDIA Parakeet TDT 0.6B (English) on the Neural Engine via FluidAudio.
actor Transcriber {
    private var asr: AsrManager?
    var isReady: Bool { asr != nil }

    func load() async throws {
        if asr != nil { return }
        let models = try await AsrModels.downloadAndLoad(version: .v2)
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        asr = manager
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        guard let asr else { return "" }
        var audio = samples
        if audio.count < Segmenter.rate { audio += [Float](repeating: 0, count: Segmenter.rate - audio.count) }
        var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        return try await asr.transcribe(audio, decoderState: &state).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct Line: Identifiable, Codable, Hashable {
    var id = UUID()
    var speaker: String      // "Me" or "Them"
    var start: Double
    var end: Double
    var text: String
}

func clock(_ seconds: Double) -> String {
    let s = Int(seconds)
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
}

func transcriptText(_ lines: [Line]) -> String {
    lines.map { "[\(clock($0.start))] \($0.speaker): \($0.text)" }.joined(separator: "\n")
}

// MARK: - Notes

public struct ActionItem: Codable, Hashable, Sendable {
    public var task: String
    public var owner: String
    public var due: String
    public init(task: String, owner: String = "", due: String = "") { self.task = task; self.owner = owner; self.due = due }
}

/// One subject discussed in the meeting, with what was said about it.
public struct Topic: Codable, Hashable, Sendable {
    public var heading: String
    public var points: [String]
    public init(heading: String, points: [String] = []) { self.heading = heading; self.points = points }
}

public struct Notes: Codable, Hashable, Sendable {
    public var title: String
    public var summary: String
    /// The notes body: one section per subject, in the order discussed. Notes written before topics have none.
    public var topics: [Topic]
    /// Older notes (and their notes.json) keep a flat list here; new notes leave it empty.
    public var key_points: [String]
    public var decisions: [String]
    public var action_items: [ActionItem]
    public var open_questions: [String]
    public init(title: String = "", summary: String = "", topics: [Topic] = [], key_points: [String] = [], decisions: [String] = [], action_items: [ActionItem] = [], open_questions: [String] = []) {
        self.title = title; self.summary = summary; self.topics = topics; self.key_points = key_points; self.decisions = decisions; self.action_items = action_items; self.open_questions = open_questions
    }

    private enum CodingKeys: String, CodingKey { case title, summary, topics, key_points, decisions, action_items, open_questions }

    /// Every field is optional when reading, so old notes.json files (no topics) and model replies that skip a
    /// section still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        topics = try c.decodeIfPresent([Topic].self, forKey: .topics) ?? []
        key_points = try c.decodeIfPresent([String].self, forKey: .key_points) ?? []
        decisions = try c.decodeIfPresent([String].self, forKey: .decisions) ?? []
        action_items = try c.decodeIfPresent([ActionItem].self, forKey: .action_items) ?? []
        open_questions = try c.decodeIfPresent([String].self, forKey: .open_questions) ?? []
    }
}

enum Template: String, CaseIterable, Identifiable, Codable {
    case general, investor, customer, oneOnOne
    var id: String { rawValue }
    var label: String {
        switch self {
        case .general: return "General meeting"
        case .investor: return "Investor meeting"
        case .customer: return "Customer call"
        case .oneOnOne: return "1:1"
        }
    }
    var guidance: String {
        switch self {
        case .general:
            return "This is a general business meeting."
        case .investor:
            return "This is a meeting with an investor. In topics, capture the investor's questions, concerns, signals of interest, and anything they asked to see next."
        case .customer:
            return "This is a customer call. In topics, capture the customer's problems, current tools, budget, timeline, decision process, and objections, in their words where possible."
        case .oneOnOne:
            return "This is a 1:1 meeting. In topics, capture updates, blockers, feedback given, and support requested."
        }
    }
}

/// Writes the notes with a local model. Two kinds of local server:
/// - Ollama (default), model names like "gemma4:e4b"
/// - an OpenAI-compatible server such as mlx_lm.server on port 8090, model names "mlx:<id>"
enum Summarizer {
    enum Skill { case notes, chat }

    static let ollama = URL(string: "http://127.0.0.1:11434")!
    static let mlx = URL(string: "http://127.0.0.1:8090")!
    static let llama = URL(string: "http://127.0.0.1:8090")!

    static func endpoint(for config: NotesConfig) -> URL {
        URL(string: "http://127.0.0.1:\(config.port ?? 8090)")!
    }

    /// The built-in notes prompt, used when the installed model pack has no prompt of its own. Tuned prompts ship in
    /// the model pack (`inferoid_notes.json`, see `NotesPrompt`), next to the weights they were tuned for.
    static let system = """
    You write meeting notes from a transcript. "Me" is the person who recorded the meeting; "Them" or a calendar attendee name is everyone else on the call.
    Rules:
    - Use only facts stated in the transcript. Never invent names, numbers, dates, or commitments.
    - The transcript comes from speech recognition and may contain misheard words; prefer the most plausible reading.
    - title: 3-8 words.
    - summary: 1-2 sentences on what the meeting was about and where it ended.
    - topics: one per subject discussed, in order. heading: a few words naming it. points: the specific things said about it.
    - decisions: things both sides agreed on. Empty list if none.
    - action_items: concrete next steps. owner is "Me", a listed attendee name, "Them", or "" if unclear. due is the date or time said in the meeting, or "".
    - open_questions: questions raised and not answered.
    Return only JSON matching the schema.
    """

    static let schemaHint = """
    Reply with one JSON object and nothing else, in this shape:
    {"title": "...", "summary": "...", "topics": [{"heading": "...", "points": ["..."]}], "decisions": ["..."], \
    "action_items": [{"task": "...", "owner": "...", "due": "..."}], "open_questions": ["..."]}
    """

    static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": ["type": "string"],
            "summary": ["type": "string"],
            "topics": ["type": "array", "items": [
                "type": "object",
                "properties": ["heading": ["type": "string"], "points": ["type": "array", "items": ["type": "string"]]],
                "required": ["heading", "points"],
            ]],
            "decisions": ["type": "array", "items": ["type": "string"]],
            "action_items": ["type": "array", "items": [
                "type": "object",
                "properties": ["task": ["type": "string"], "owner": ["type": "string"], "due": ["type": "string"]],
                "required": ["task", "owner", "due"],
            ]],
            "open_questions": ["type": "array", "items": ["type": "string"]],
        ],
        "required": ["title", "summary", "topics", "decisions", "action_items", "open_questions"],
    ]

    struct Result { var notes: Notes; var seconds: Double; var promptTokens: Int; var outputTokens: Int; var raw: String }

    static func models() async -> [String] {
        var names: [String] = []
        if let (data, _) = try? await URLSession.shared.data(from: ollama.appendingPathComponent("api/tags")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = json["models"] as? [[String: Any]] {
            names += list.compactMap { $0["name"] as? String }.sorted()
        }
        let managedConfig = NotesConfig.load().flatMap { $0.isInkling ? nil : $0 }
        var request = URLRequest(url: (managedConfig.map { endpoint(for: $0) } ?? mlx).appendingPathComponent("v1/models"))
        request.timeoutInterval = 1
        if let (data, _) = try? await URLSession.shared.data(for: request),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = json["data"] as? [[String: Any]] {
            let prefix = managedConfig?.isLlama == true ? "llama:" : "mlx:"
            names += list.compactMap { $0["id"] as? String }.map { prefix + $0 }
        }
        if let managed = NotesConfig.defaultModel {
            names.removeAll { $0 == managed }
            names.insert(managed, at: 0)
        }
        return names
    }

    static func displayName(_ model: String) -> String {
        if model.hasPrefix("inkling:") { return "Inkling 2 Mini" }
        if let c = NotesConfig.load(), model == c.appModel {
            let label = c.isLlama ? (c.display ?? "Gemma 4 E4B") : c.model.replacingOccurrences(of: "inferoid-notes-", with: "").uppercased()
            return "Inferoid notes model (\(label))"
        }
        return model.hasPrefix("mlx:") ? "MLX " + (model.split(separator: "/").last.map(String.init) ?? model) : model
    }

    /// The one skill-to-adapter mapping. Adding a skill is one case here.
    static func adapter(for skill: Skill, config: NotesConfig? = NotesConfig.load()) -> (id: Int, scale: Double)? {
        guard let config, config.isLlama else { return nil }
        let name = skill == .notes ? "notes" : "brain"
        guard let id = config.adapters.firstIndex(where: { $0.name == name }) else { return nil }
        return (id, config.adapters[id].scale)
    }

    static func llamaRequestBody(system: String, user: String, model: String, maxTokens: Int,
                                 skill: Skill, config: NotesConfig) -> [String: Any] {
        llamaRequestBody(system: system, turns: [ChatTurn(role: "user", text: user)], model: model, maxTokens: maxTokens,
                         skill: skill, config: config)
    }

    static func llamaRequestBody(system: String, turns: [ChatTurn], model: String, maxTokens: Int,
                                 skill: Skill, config: NotesConfig) -> [String: Any] {
        // Thinking off: Gemma 4 can think first, which only delays the first visible word of a notes or chat reply.
        var body: [String: Any] = ["model": String(model.dropFirst("llama:".count)), "stream": true,
                                    "temperature": 0.2, "max_tokens": maxTokens,
                                    "chat_template_kwargs": ["enable_thinking": false],
                                    "messages": messages(system: system, turns: turns)]
        if let effort = config.reasoning_effort {
            body["chat_template_kwargs"] = ["enable_thinking": false, "reasoning_effort": effort]
        }
        // Always send every adapter's scale so a request never inherits another skill's adapter: the chosen one at its
        // scale, all others at 0 (plain base when the skill has no adapter).
        if !config.adapters.isEmpty {
            let chosen = adapter(for: skill, config: config)
            body["lora"] = config.adapters.indices.map { ["id": $0, "scale": $0 == chosen?.id ? chosen!.scale : 0.0] }
        }
        return body
    }

    /// Tells the model how the user spells the names and terms in their meetings.
    static func glossaryLine(_ terms: [String]) -> String {
        terms.isEmpty ? "" : "\nThe user's glossary: " + terms.joined(separator: ", ")
            + ". When the transcript means one of these (even misheard, e.g. split into other words), write it exactly as spelled here."
    }

    /// The first {...} object in a reply (tolerates code fences or text around it).
    static func extractJSON(_ text: String) -> String {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b else { return text }
        return String(text[a ... b])
    }

    static func run(transcript: String, template: Template, model: String, context: Int = 32768,
                    attendeeNames: [String] = [], instructions: String = "", meName: String = "", glossary: [String] = [],
                    onText: (@Sendable (String) -> Void)? = nil) async throws -> Result {
        var tries = 0
        while true {
            do {
                return try await stream(transcript: transcript, template: template, model: model, context: context,
                                        attendeeNames: attendeeNames, constrained: !model.hasPrefix("mlx:") && !model.hasPrefix("llama:") && !model.hasPrefix("inkling:"), maxTokens: nil,
                                        instructions: instructions, meName: meName, glossary: glossary, onText: onText)
            } catch let error as NSError where error.localizedDescription.contains("not valid JSON") && tries < 2 {
                // The model broke the JSON. Try again (up to 3 in all); the transcript is cached, so this costs only the writing.
                tries += 1
                continue
            } catch let error as NSError where error.localizedDescription.contains("structured output") {
                // Some Ollama builds lack the grammar library for some engines; ask for the same JSON in the prompt instead.
                return try await stream(transcript: transcript, template: template, model: model, context: context,
                                        attendeeNames: attendeeNames, constrained: false, maxTokens: nil,
                                        instructions: instructions, meName: meName, glossary: glossary, onText: onText)
            }
        }
    }

    /// Reads the transcript so far without writing notes (1 output token), so the server caches it.
    /// At the end of the meeting only the last minute is still unread.
    static func prefill(transcript: String, template: Template, model: String, context: Int = 32768,
                        attendeeNames: [String] = [], instructions: String = "", meName: String = "", glossary: [String] = []) async {
        _ = try? await stream(transcript: transcript, template: template, model: model, context: context,
                              attendeeNames: attendeeNames, constrained: false, maxTokens: 1, instructions: instructions, meName: meName, glossary: glossary,
                              onText: nil, prefillOnly: true)
    }

    private static func fail(_ message: String, _ code: Int = 1) -> NSError {
        NSError(domain: "Summarizer", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Raw ChatML prompt for the MLX server (Qwen family). Mid-meeting reads stop right after the transcript, so each one
    /// is an exact prefix of the next and of the final request: models with linear-attention layers (Qwen 3.5/3.6)
    /// can only reuse a cached prompt that is an exact prefix.
    private static func chatML(system: String, user: String, open: Bool) -> String {
        chatML(system: system, turns: [ChatTurn(role: "user", text: user)], open: open)
    }

    /// Raw Gemma 4 prompt (our fine-tuned note models). No <|think|> token, so the model does not think first.
    /// The server does not add <bos> to raw prompts, so it is written here.
    private static func gemma(system: String, user: String, open: Bool) -> String {
        gemma(system: system, turns: [ChatTurn(role: "user", text: user)], open: open)
    }

    /// Multi-turn Gemma 4 prompt. Earlier turns are written exactly as before, so each request extends the last one.
    static func gemma(system: String, turns: [ChatTurn], open: Bool) -> String {
        var s = "<bos><|turn>system\n" + system + "<turn|>\n"
        for (i, t) in turns.enumerated() {
            s += (t.role == "assistant" ? "<|turn>model\n" : "<|turn>user\n") + t.text
            if !(open && i == turns.count - 1) { s += "<turn|>\n" }
        }
        return open ? s : s + "<|turn>model\n"
    }

    private static func chatML(system: String, turns: [ChatTurn], open: Bool) -> String {
        var s = "<|im_start|>system\n" + system + "<|im_end|>\n"
        for (i, t) in turns.enumerated() {
            s += "<|im_start|>" + (t.role == "assistant" ? "assistant" : "user") + "\n" + t.text
            if !(open && i == turns.count - 1) { s += "<|im_end|>\n" }
        }
        return open ? s : s + "<|im_start|>assistant\n<think>\n\n</think>\n\n"
    }

    static func messages(system: String, turns: [ChatTurn]) -> [[String: String]] {
        [["role": "system", "content": system]] + turns.map { ["role": $0.role == "assistant" ? "assistant" : "user", "content": $0.text] }
    }

    static func isGemma(_ model: String) -> Bool {
        let m = model.lowercased()
        return m.contains("gemma") || m.contains("e4b") || m.contains("e2b")
    }

    private static func stream(transcript: String, template: Template, model: String, context: Int,
                               attendeeNames: [String], constrained: Bool,
                               maxTokens: Int?, instructions: String = "", meName: String = "", glossary: [String] = [], onText: (@Sendable (String) -> Void)?,
                               prefillOnly: Bool = false) async throws -> Result {
        // The user's instructions go in the same slot as the meeting-type guidance the model was trained with;
        // the output sections never change (the note template only changes how they are shown).
        let attendees = attendeeNames.isEmpty ? "" : "\nAttendees on the calendar event: " + attendeeNames.joined(separator: ", ") + ". Use these names for action-item owners when appropriate."
        let me = meName.isEmpty ? "" : "\n\"Me\" is \(meName)."
            + Summarizer.glossaryLine(glossary)
        let prompt = NotesPrompt.for(model: model)
        let sys = prompt.system + "\n" + template.guidance + me + attendees + (instructions.isEmpty ? "" : " " + instructions) + "\n" + prompt.hint
        let user = "Transcript:\n" + (prefillOnly && model.hasPrefix("mlx:") ? transcript + "\n" : transcript)
        let r = try await send(system: sys, user: user, model: model, context: context, format: constrained ? schema : nil,
                               maxTokens: maxTokens ?? 4000, open: prefillOnly, onText: onText)
        if maxTokens != nil {
            return Result(notes: Notes(),
                          seconds: r.seconds, promptTokens: r.promptTokens, outputTokens: r.outputTokens, raw: r.content)
        }
        let json = extractJSON(r.content)
        do {
            let notes = try JSONDecoder().decode(Notes.self, from: Data(json.utf8))
            return Result(notes: notes, seconds: r.seconds, promptTokens: r.promptTokens, outputTokens: r.outputTokens, raw: json)
        } catch {
            throw fail("The model's notes were not valid JSON: \(r.content.prefix(200))")
        }
    }

    /// Plain text answer (the Ask tab). Same servers and prompt formats as the notes.
    static func complete(system: String, user: String, model: String, maxTokens: Int = 1500, context: Int = 32768,
                         onText: (@Sendable (String) -> Void)? = nil) async throws -> String {
        try await send(system: system, user: user, model: model, context: context, format: nil,
                       maxTokens: maxTokens, open: false, onText: onText, skill: .chat).content
    }

    /// A chat reply to the whole thread. `turns` ends with the new user message and is append-only: every earlier turn
    /// is sent exactly as last time, so the server reuses its cache and reads only the new message.
    static func chat(system: String, turns: [ChatTurn], model: String, maxTokens: Int, context: Int = 32768,
                     onText: (@Sendable (String) -> Void)? = nil) async throws -> String {
        try await send(system: system, turns: turns, model: model, context: context, format: nil,
                       maxTokens: maxTokens, open: false, onText: onText, skill: .chat).content
    }

    /// Reads the thread plus the start of the next message (its records) while the user is still typing, writing 1
    /// token, so the answer starts at once. Ollama is skipped (its cache does not keep a partial message).
    static func prefillChat(system: String, turns: [ChatTurn], model: String, context: Int = 32768) async {
        guard model.hasPrefix("inkling:") || model.hasPrefix("llama:") || model.hasPrefix("mlx:") else { return }
        _ = try? await send(system: system, turns: turns, model: model, context: context, format: nil,
                            maxTokens: 1, open: true, onText: nil, skill: .chat)
    }

    struct Sent { var content: String; var seconds: Double; var promptTokens: Int; var outputTokens: Int }

    /// One streamed request to Ollama (/api/chat), llama-server (/v1/chat/completions), or MLX (/v1/completions).
    /// `open` stops the prompt right after the user text (prefill only).
    private static func send(system sys: String, user: String, model: String, context: Int, format: [String: Any]?,
                               maxTokens: Int, open: Bool, onText: (@Sendable (String) -> Void)?,
                               skill: Skill = .notes) async throws -> Sent {
        try await send(system: sys, turns: [ChatTurn(role: "user", text: user)], model: model, context: context, format: format,
                       maxTokens: maxTokens, open: open, onText: onText, skill: skill)
    }

    /// Body of a raw Inkling request to g13 (`/v1/completions`): the prompt ends in the open final-answer channel.
    static func inklingRequestBody(system: String, turns: [ChatTurn], model: String, maxTokens: Int, open: Bool) -> [String: Any] {
        let prompt: String
        if open, let last = turns.last {
            prompt = InklingPrompt.prefix(system: system, turns: Array(turns.dropLast()), partial: last.text)
        } else {
            prompt = InklingPrompt.render(system: system, turns: turns)
        }
        return ["model": String(model.dropFirst("inkling:".count)), "stream": true, "temperature": 0.2,
                "max_tokens": maxTokens, "stop": InklingPrompt.stops, "prompt": prompt]
    }

    /// Local servers (g13 for Inkling, llama-server, MLX) answer one request at a time; two at once (a chat, the journal
    /// summary, a routine, read-ahead while typing) can crash them. Requests take turns, and if the server died
    /// ("generation thread died", refused connection) it is restarted and the request tried once more.
    private static func send(system sys: String, turns: [ChatTurn], model: String, context: Int, format: [String: Any]?,
                               maxTokens: Int, open: Bool, onText: (@Sendable (String) -> Void)?,
                               skill: Skill = .notes) async throws -> Sent {
        let local = model.hasPrefix("inkling:") || model.hasPrefix("llama:") || model.hasPrefix("mlx:")
        guard local else {
            return try await sendOnce(system: sys, turns: turns, model: model, context: context, format: format,
                                      maxTokens: maxTokens, open: open, onText: onText, skill: skill)
        }
        await ModelGate.shared.acquire()
        do {
            let sent: Sent
            do {
                sent = try await sendOnce(system: sys, turns: turns, model: model, context: context, format: format,
                                          maxTokens: maxTokens, open: open, onText: onText, skill: skill)
            } catch where isDeadServer(error) && !Task.isCancelled {
                try await ModelManager.shared.restart(model)
                sent = try await sendOnce(system: sys, turns: turns, model: model, context: context, format: format,
                                          maxTokens: maxTokens, open: open, onText: onText, skill: skill)
            }
            await ModelGate.shared.release()
            await MainActor.run { ModelHealth.shared.report(nil) }
            return sent
        } catch {
            await ModelGate.shared.release()
            if !Task.isCancelled && !(error is CancellationError) {
                let message = error.localizedDescription
                await MainActor.run { ModelHealth.shared.report(message) }
            }
            throw error
        }
    }

    static func isDeadServer(_ error: Error) -> Bool {
        if let url = error as? URLError, [.cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(url.code) { return true }
        let text = error.localizedDescription.lowercased()
        return text.contains("thread died") || text.contains("model server error 404") || text.contains("model server error 500")
            || text.contains("model server error 503")
    }

    private static func sendOnce(system sys: String, turns: [ChatTurn], model: String, context: Int, format: [String: Any]?,
                                 maxTokens: Int, open: Bool, onText: (@Sendable (String) -> Void)?,
                                 skill: Skill = .notes) async throws -> Sent {
        let isMLX = model.hasPrefix("mlx:")
        let isLlama = model.hasPrefix("llama:")
        let isInkling = model.hasPrefix("inkling:")
        var body: [String: Any]
        var request: URLRequest
        if isInkling, let brain = BrainModelConfig.load() {
            body = inklingRequestBody(system: sys, turns: turns, model: model, maxTokens: maxTokens, open: open)
            request = URLRequest(url: brain.endpoint.appendingPathComponent("v1/completions"))
        } else if isMLX {
            let prompt = isGemma(model) ? gemma(system: sys, turns: turns, open: open) : chatML(system: sys, turns: turns, open: open)
            body = ["model": String(model.dropFirst(4)), "stream": true, "temperature": 0.2,
                    "max_tokens": maxTokens, "stream_options": ["include_usage": true], "prompt": prompt]
            request = URLRequest(url: mlx.appendingPathComponent("v1/completions"))
        } else if isLlama, let config = NotesConfig.load(), config.prompt_format == "inkling" {
            body = inklingRequestBody(system: sys, turns: turns, model: "inkling:" + String(model.dropFirst("llama:".count)),
                                      maxTokens: maxTokens, open: open)
            request = URLRequest(url: endpoint(for: config).appendingPathComponent("v1/completions"))
        } else if isLlama, let config = NotesConfig.load() {
            body = llamaRequestBody(system: sys, turns: turns, model: model, maxTokens: maxTokens, skill: skill, config: config)
            request = URLRequest(url: endpoint(for: config).appendingPathComponent("v1/chat/completions"))
        } else {
            var options: [String: Any] = ["temperature": 0.2, "num_ctx": context]
            if open || maxTokens < 4000 { options["num_predict"] = maxTokens }
            body = ["model": model, "stream": true, "think": false, "keep_alive": "30m", "options": options,
                    "messages": messages(system: sys, turns: turns)]
            if let format { body["format"] = format }
            request = URLRequest(url: ollama.appendingPathComponent("api/chat"))
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 900
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let started = Date()
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        var content = "", promptTokens = 0, outputTokens = 0, errorText = ""
        for try await line in bytes.lines {
            var payload = Substring(line)
            if isMLX || isLlama || isInkling {
                guard payload.hasPrefix("data:") else { if status >= 400 { errorText += line }; continue }
                payload = payload.dropFirst(5).drop { $0 == " " }
                if payload == "[DONE]" { break }
            }
            guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
                if status >= 400 { errorText += line }
                continue
            }
            if let error = json["error"] {
                let text = (error as? String) ?? ((error as? [String: Any])?["message"] as? String) ?? "\(error)"
                throw fail(((isMLX || isLlama || isInkling) ? "Model server: " : "Ollama: ") + text, status)
            }
            if isMLX || isLlama || isInkling {
                if let choices = json["choices"] as? [[String: Any]],
                   let piece = (choices.first?["text"] as? String) ?? ((choices.first?["delta"] as? [String: Any])?["content"] as? String) {
                    content += piece
                    onText?(content)
                }
                if let usage = json["usage"] as? [String: Any] {
                    promptTokens = usage["prompt_tokens"] as? Int ?? promptTokens
                    outputTokens = usage["completion_tokens"] as? Int ?? outputTokens
                }
            } else {
                if let piece = (json["message"] as? [String: Any])?["content"] as? String, !piece.isEmpty {
                    content += piece
                    onText?(content)
                }
                if json["done"] as? Bool == true {
                    promptTokens = json["prompt_eval_count"] as? Int ?? 0
                    outputTokens = json["eval_count"] as? Int ?? 0
                }
            }
        }
        if status >= 400 { throw fail("Model server error \(status): \(errorText.prefix(300))", status) }
        return Sent(content: content, seconds: Date().timeIntervalSince(started), promptTokens: promptTokens, outputTokens: outputTokens)
    }
}

// MARK: - The notes prompt

/// The notes prompt for a model. A model pack can carry its own, tuned for its weights, in `inferoid_notes.json`:
/// `{"version": "...", "system": "...", "hint": "..."}` ("hint" optional). Without one the built-in prompt is used.
struct NotesPrompt: Decodable, Equatable {
    static let fileName = "inferoid_notes.json"
    static let builtIn = NotesPrompt(version: "built-in", system: Summarizer.system, hint: Summarizer.schemaHint)

    var version: String
    var system: String
    var hint: String

    init(version: String, system: String, hint: String) { self.version = version; self.system = system; self.hint = hint }

    private enum CodingKeys: String, CodingKey { case version, system, hint }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "pack"
        system = try c.decode(String.self, forKey: .system)
        hint = try c.decodeIfPresent(String.self, forKey: .hint) ?? Summarizer.schemaHint
    }

    /// The folder holding a model's files: "inkling:<dir>" and "mlx:<dir>" name it; "llama:<file.gguf>" sits in it.
    static func modelFolder(_ model: String) -> URL? {
        guard let colon = model.firstIndex(of: ":") else { return nil }
        let kind = model[..<colon], path = String(model[model.index(after: colon)...])
        guard path.hasPrefix("/") else { return nil }
        switch kind {
        case "inkling", "mlx": return URL(fileURLWithPath: path, isDirectory: true)
        case "llama": return URL(fileURLWithPath: path).deletingLastPathComponent()
        default: return nil
        }
    }

    static func load(from folder: URL) -> NotesPrompt? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)),
              let prompt = try? JSONDecoder().decode(NotesPrompt.self, from: data),
              !prompt.system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return prompt
    }

    static func `for`(model: String) -> NotesPrompt {
        modelFolder(model).flatMap(load(from:)) ?? builtIn
    }
}

// MARK: - Notes as they are written

private struct PartialAction: Decodable { var task: String?; var owner: String?; var due: String? }
private struct PartialTopic: Decodable { var heading: String?; var points: [String]? }
private struct PartialNotes: Decodable {
    var title: String?; var summary: String?; var topics: [PartialTopic]?; var key_points: [String]?; var decisions: [String]?
    var action_items: [PartialAction]?; var open_questions: [String]?
}

/// Best-effort notes from an unfinished JSON reply: closes open strings, lists and objects and drops a half-written key.
func partialNotes(_ text: String) -> Notes? {
    guard let start = text.firstIndex(of: "{") else { return nil }
    let chars = Array(text[start...])
    var stack: [Character] = []
    var expectKey: [Bool] = []
    var inString = false, escape = false, stringStart = 0, stringIsKey = false, lastCompletedKeyStart = -1
    for (i, c) in chars.enumerated() {
        if inString {
            if escape { escape = false } else if c == "\\" { escape = true } else if c == "\"" {
                inString = false
                lastCompletedKeyStart = stringIsKey ? stringStart : -1
            }
            continue
        }
        switch c {
        case "\"": inString = true; stringStart = i; stringIsKey = stack.last == "{" && (expectKey.last ?? false)
        case "{": stack.append("{"); expectKey.append(true); lastCompletedKeyStart = -1
        case "[": stack.append("["); expectKey.append(false); lastCompletedKeyStart = -1
        case "}", "]": stack.popLast(); expectKey.popLast(); lastCompletedKeyStart = -1
        case ":": if !expectKey.isEmpty { expectKey[expectKey.count - 1] = false }; lastCompletedKeyStart = -1
        case ",": if stack.last == "{" { expectKey[expectKey.count - 1] = true }; lastCompletedKeyStart = -1
        default: break
        }
    }
    var out: [Character]
    if inString {
        out = stringIsKey ? Array(chars[..<stringStart]) : chars + (escape ? [] : ["\""])
        if escape { out.removeLast(); out.append("\"") }
    } else if lastCompletedKeyStart >= 0 {
        out = Array(chars[..<lastCompletedKeyStart])
    } else {
        out = chars
    }
    while let last = out.last, last == " " || last == "\n" || last == "\t" || last == "\r" || last == "," { out.removeLast() }
    if out.last == ":" { out.append(contentsOf: "null") }
    for open in stack.reversed() { out.append(open == "{" ? "}" : "]") }
    guard let p = try? JSONDecoder().decode(PartialNotes.self, from: Data(String(out).utf8)) else { return nil }
    return Notes(title: p.title ?? "", summary: p.summary ?? "",
                 topics: (p.topics ?? []).map { Topic(heading: $0.heading ?? "", points: $0.points ?? []) },
                 key_points: p.key_points ?? [], decisions: p.decisions ?? [],
                 action_items: (p.action_items ?? []).map { ActionItem(task: $0.task ?? "", owner: $0.owner ?? "", due: $0.due ?? "") },
                 open_questions: p.open_questions ?? [])
}

/// The notes as Markdown, laid out by the note template (order, names, hidden sections). The title always comes first.
func notesMarkdown(_ n: Notes, layout: NoteLayout = .current, attendeeNames: [String] = []) -> String {
    func list(_ xs: [String]) -> String { xs.isEmpty ? "- None\n" : xs.map { "- \($0)\n" }.joined() }
    var md = "# \(n.title)\n"
    if !attendeeNames.isEmpty { md += "\nAttendees: \(attendeeNames.joined(separator: ", "))\n" }
    for s in layout.visible {
        switch s {
        case .summary:
            // The default layout keeps the summary as a plain paragraph under the title, as before.
            md += layout.name(.summary) == NoteSection.summary.defaultName ? "\n\(n.summary)\n" : "\n## \(layout.name(.summary))\n\(n.summary)\n"
        case .topics:
            // Each topic is its own section, named by the model; the template only decides where they go.
            for t in n.topics where !t.heading.isEmpty || !t.points.isEmpty {
                md += "\n## \(t.heading.isEmpty ? "Notes" : t.heading)\n" + list(t.points)
            }
        case .keyPoints: if !n.key_points.isEmpty { md += "\n## \(layout.name(s))\n" + list(n.key_points) }
        case .decisions: md += "\n## \(layout.name(s))\n" + list(n.decisions)
        case .actionItems:
            md += "\n## \(layout.name(s))\n"
            md += n.action_items.isEmpty ? "- None\n" : n.action_items.map { a in
                "- [ ] \(a.task)" + (a.owner.isEmpty ? "" : " (\(a.owner))") + (a.due.isEmpty ? "" : ", due \(a.due)") + "\n"
            }.joined()
        case .openQuestions: md += "\n## \(layout.name(s))\n" + list(n.open_questions)
        }
    }
    return md
}

// MARK: - Storage: plain Markdown files in ~/Documents/Inferoid Notes

/// Where an app built on this kit keeps its data. Another app (for example a business edition) sets
/// `folderName` once at launch so its meetings and settings never mix with the personal app's.
public enum InferoidPaths {
    public static var folderName = "Inferoid Notes"
    /// The mounted encrypted vault (set by `Vault.open()`). When set, all private data lives inside it.
    public internal(set) static var privateRoot: URL?
    /// Meetings (Markdown). Inside the vault when it is open; ~/Documents/<folderName> before the vault existed.
    public static var documents: URL {
        if let privateRoot { return privateRoot.appendingPathComponent("Meetings", isDirectory: true) }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(folderName)
    }
    /// App state that is not a meeting (chats, feedback outbox, workflows). Inside the vault when it is open.
    public static var support: URL {
        if let privateRoot { return privateRoot.appendingPathComponent("Support", isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(folderName, isDirectory: true)
    }
}

enum Store {
    static var root: URL { InferoidPaths.documents }

    /// Records predate the Brain setting. Treat absent or malformed metadata as included.
    static func includeInBrain(in folder: URL) -> Bool {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("meta.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object["includeInBrain"] as? Bool else { return true }
        return value
    }

    static func setIncludeInBrain(_ included: Bool, in folder: URL) throws {
        let url = folder.appendingPathComponent("meta.json")
        var object: [String: Any] = [:]
        if let data = try? Data(contentsOf: url) {
            guard let existing = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "Store", code: 2, userInfo: [NSLocalizedDescriptionKey: "Record metadata is invalid."])
            }
            object = existing
        }
        object["includeInBrain"] = included
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            .write(to: url, options: .atomic)
    }

    @discardableResult
    static func save(started: Date, lines: [Line], notes: Notes?, meta: [String: Any],
                     attendeeNames: [String] = [], to dir: URL? = nil) throws -> URL {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HHmm"
        let safeTitle = (notes?.title ?? "Meeting").replacingOccurrences(of: "/", with: "-")
        let folder = dir ?? root.appendingPathComponent("\(stamp.string(from: started)) \(safeTitle)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ("# Transcript\n\n" + lines.map { "**[\(clock($0.start))] \($0.speaker):** \($0.text)\n" }.joined(separator: "\n"))
            .write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        if let notes {
            try notesMarkdown(notes, attendeeNames: attendeeNames).write(to: folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
            // Every section, whatever the template hides, so the notes can be shown another way later.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(notes).write(to: folder.appendingPathComponent("notes.json"))
        }
        var m = meta
        let privateAtCreation = (m["privateMode"] as? Bool) ?? false
        m["includeInBrain"] = privateAtCreation ? false : ((m["includeInBrain"] as? Bool) ?? true)
        m["started"] = ISO8601DateFormatter().string(from: started)
        m["lines"] = lines.count
        try JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys])
            .write(to: folder.appendingPathComponent("meta.json"))
        return folder
    }

    /// Renames one saved transcript label without touching transcript text.
    @discardableResult
    static func renameSpeaker(in folder: URL, from oldName: String, to newName: String) throws -> String {
        let cleanName = String(newName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !cleanName.isEmpty, !cleanName.contains("\n"), !cleanName.contains("\r") else {
            throw NSError(domain: "Store", code: 1, userInfo: [NSLocalizedDescriptionKey: "Speaker name cannot be empty."])
        }
        let url = folder.appendingPathComponent("transcript.md")
        let text = try String(contentsOf: url, encoding: .utf8)
        let updated = text.replacingOccurrences(of: "] \(oldName):**", with: "] \(cleanName):**")
        try updated.write(to: url, atomically: true, encoding: .utf8)
        return updated
    }

    /// Saves notes the user edited. notes.md is what chat, search and "Send to" read; notes.json keeps the
    /// model's original version, and meta.json records when the notes were last edited by hand.
    static func saveNotes(_ text: String, in folder: URL) throws {
        try text.write(to: folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let metaURL = folder.appendingPathComponent("meta.json")
        var meta = ((try? Data(contentsOf: metaURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
        meta["notes_edited"] = ISO8601DateFormatter().string(from: Date())
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: metaURL)
    }

    /// Trimmed, non-empty, single-line names, first spelling kept, at most 80 characters each.
    static func cleanNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.compactMap { raw -> String? in
            let name = String(raw.components(separatedBy: .newlines).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            guard !name.isEmpty, name != "Me", seen.insert(name.lowercased()).inserted else { return nil }
            return name
        }
    }

    /// The transcript label for everyone on the other side: their name when there is exactly one, else "Them".
    static func otherLabel(for attendees: [String]) -> String { attendees.count == 1 ? attendees[0] : "Them" }

    static func attendees(in folder: URL) -> [String] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("meta.json")),
              let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return meta["attendees"] as? [String] ?? []
    }

    /// Saves who was in a meeting: meta.json, the "Attendees:" line in notes.md, and the other side's transcript
    /// label when it is a single person. Returns the updated transcript.
    @discardableResult
    static func setAttendees(_ names: [String], in folder: URL, meName: String? = nil) throws -> String {
        let names = cleanNames(names)
        let metaURL = folder.appendingPathComponent("meta.json")
        var meta = ((try? Data(contentsOf: metaURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
        if names.isEmpty { meta.removeValue(forKey: "attendees") } else { meta["attendees"] = names }
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: metaURL)

        let transcriptURL = folder.appendingPathComponent("transcript.md")
        var transcript = (try? String(contentsOf: transcriptURL, encoding: .utf8)) ?? ""
        let others = speakers(in: transcript).subtracting(["Me"])

        // The notes say "Them" (or the old name) where the transcript did: use the names the user gave.
        let notesURL = folder.appendingPathComponent("notes.md")
        if let notes = try? String(contentsOf: notesURL, encoding: .utf8) {
            var named = withAttendeesLine(notes, names)
            let oldOther = others.count == 1 ? others.first! : "Them"
            named = renamingSpeaker(named, from: oldOther, to: otherLabel(for: names))
            if let meName { named = renamingSpeaker(named, from: "Me", to: meName) }
            try named.write(to: notesURL, atomically: true, encoding: .utf8)
        }

        if others.count == 1, let old = others.first, old != otherLabel(for: names) {
            transcript = try renameSpeaker(in: folder, from: old, to: otherLabel(for: names))
        }
        return transcript
    }

    /// Notes text with a speaker label ("Them", "Me", or an earlier name) replaced by a name, as a whole word and
    /// in the possessive ("Them's platform" becomes "Isaac's platform"). Lowercase "me" in a sentence is left alone.
    static func renamingSpeaker(_ notes: String, from old: String, to new: String) -> String {
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !old.isEmpty, !new.isEmpty, old != new,
              let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: old) + "(?![\\p{L}\\p{N}])")
        else { return notes }
        let template = NSRegularExpression.escapedTemplate(for: new)
        return notes.components(separatedBy: "\n").map { line in
            line.hasPrefix("Attendees: ") ? line
                : regex.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: template)
        }.joined(separator: "\n")
    }

    /// notes.md with its "Attendees:" line (under the title) replaced, added or removed.
    static func withAttendeesLine(_ notes: String, _ names: [String]) -> String {
        var lines = notes.components(separatedBy: "\n")
        let line = "Attendees: " + names.joined(separator: ", ")
        if let i = lines.prefix(4).firstIndex(where: { $0.hasPrefix("Attendees: ") }) {
            if names.isEmpty {
                lines.remove(at: i)
                if i > 0, i < lines.count, lines[i - 1].isEmpty, lines[i].isEmpty { lines.remove(at: i) }
            } else { lines[i] = line }
        } else if !names.isEmpty, lines.first?.hasPrefix("# ") == true {
            lines.insert(contentsOf: ["", line], at: 1)
        }
        return lines.joined(separator: "\n")
    }

    /// Speaker labels used in a saved transcript ("**[01:02] Name:** text").
    static func speakers(in transcript: String) -> Set<String> {
        var out = Set<String>()
        for line in transcript.split(separator: "\n") where line.hasPrefix("**[") {
            guard let close = line.range(of: "] "), let end = line.range(of: ":**", range: close.upperBound..<line.endIndex) else { continue }
            out.insert(String(line[close.upperBound..<end.lowerBound]))
        }
        return out
    }
}

/// One request at a time to the local model server, first come first served.
actor ModelGate {
    static let shared = ModelGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

/// Whether the local model answered its last request (Home shows it as a green or red light).
@MainActor
final class ModelHealth: ObservableObject {
    static let shared = ModelHealth()
    @Published private(set) var lastError: String?
    @Published private(set) var lastOK: Date?
    @Published var restarting = false

    func report(_ error: String?) {
        if let error { lastError = error } else { lastError = nil; lastOK = Date() }
    }
}
