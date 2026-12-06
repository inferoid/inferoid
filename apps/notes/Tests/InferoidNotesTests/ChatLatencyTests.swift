import XCTest
@testable import InferoidNotesKit

/// 24 GB Macs: chat's first word within 8 s (owner, 12-06).
final class ChatLatencyTests: XCTestCase {
    func testTwentyFourGigabyteTier() {
        XCTAssertTrue(MacTier.is24GB(bytes: 25_769_803_776))     // what a 24 GB Mac reports
        XCTAssertFalse(MacTier.is24GB(bytes: 17_179_869_184))    // 16 GB
        XCTAssertFalse(MacTier.is24GB(bytes: 34_359_738_368))    // 32 GB
    }

    func testRecordsGoAsTheirOwnMessageOnlyForLlamaModelsOn24GB() {
        XCTAssertTrue(ChatStore.evidenceAsOwnMessage("llama:qwen4", is24GB: true))
        XCTAssertFalse(ChatStore.evidenceAsOwnMessage("inkling:inkling-2-mini", is24GB: true))   // g13 reuses any prefix
        XCTAssertFalse(ChatStore.evidenceAsOwnMessage("llama:qwen4", is24GB: false))
    }

    @MainActor
    func testLaterTurnsResendTheRecordsAsTheSameSeparateMessage() {
        var asked = ChatMessage(role: "user", text: "What did Issac want?", prompt: "User: What did Issac want?")
        asked.evidence = "Meeting excerpts that may help:\n- Them: January works."
        let turns = ChatStore.turns([asked, ChatMessage(role: "assistant", text: "A January pilot.")])
        XCTAssertEqual(turns.map(\.role), ["user", "user", "assistant"])
        XCTAssertEqual(turns[0].text, asked.evidence)
        XCTAssertEqual(turns[1].text, "User: What did Issac want?")
    }

    @MainActor
    func testUnreadRecordsAreCutToTheSmallerBudget() {
        let line = "We agreed the budget for the pilot stays at the number we discussed, with the budget review in January and a budget owner named. "
        let meetings = (0..<4).map { i in
            Meeting(folder: URL(fileURLWithPath: "/tmp/latency-\(i)"), title: "Budget \(i)", date: "2026-12-0\(i + 1)",
                    notes: String(repeating: line + "\n", count: 60), transcript: "", includeInBrain: true)
        }
        let question = "What did we decide about the budget?"
        let full = ChatStore.evidence(for: question, history: [], meetings: meetings).text
        let cut = ChatStore.evidence(for: question, history: [], meetings: meetings, budget: ChatStore.unreadEvidenceBudget).text
        XCTAssertGreaterThan(full.count, cut.count)
        XCTAssertLessThanOrEqual(cut.count, ChatStore.unreadEvidenceBudget * 2 + 400)
    }

    /// 12-06 app test: one long transcript matched more lines than the 4,400 budget, the whole record was skipped and the
    /// model got an empty excerpts section ("I don't have any excerpts").
    @MainActor
    func testALongRecordIsCutToTheBudgetNotDropped() {
        let transcript = (0..<400).map { "[\($0 / 60):\(String(format: "%02d", $0 % 60))] Them: the teletext button should move to the menu, line \($0)." }
            .joined(separator: "\n")
        let meeting = Meeting(folder: URL(fileURLWithPath: "/tmp/latency-long"), title: "Remote design", date: "2026-11-07",
                              notes: "", transcript: transcript, includeInBrain: true)
        let question = "What did we decide about teletext for the remote?"
        let cut = ChatStore.evidence(for: question, history: [], meetings: [meeting], budget: ChatStore.unreadEvidenceBudget).text
        XCTAssertTrue(cut.contains("teletext"), cut)
        XCTAssertLessThanOrEqual(cut.count, ChatStore.unreadEvidenceBudget + 400)
    }
}
