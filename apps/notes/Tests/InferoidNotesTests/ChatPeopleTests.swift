import XCTest
@testable import InferoidNotesKit

/// Questions that name someone you met find that meeting, and search-off replies say how to turn search on.
final class ChatPeopleTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("people-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { if let dir { try? FileManager.default.removeItem(at: dir) } }

    private func meeting(_ name: String, date: String, attendees: [String]) throws -> Meeting {
        let folder = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["attendees": attendees]).write(to: folder.appendingPathComponent("meta.json"))
        return Meeting(folder: folder, title: name, date: date, notes: "Them: wants the pilot in January.",
                       transcript: "Them: January works.", includeInBrain: true)
    }

    func testQuestionNamingAnAttendeeFindsTheMeeting() throws {
        let issac = try meeting("Pilot call", date: "2026-12-02", attendees: ["Issac"])
        let other = try meeting("Standup", date: "2026-12-03", attendees: ["Dana Lee"])
        let found = ChatStore.meetingsNaming("What did Issac want in our meeting?", in: [issac, other])
        XCTAssertEqual(found.map(\.meeting.title), ["Pilot call"])
        XCTAssertEqual(found.first?.people, ["Issac"])
        // One letter off still matches; a last name alone is enough.
        XCTAssertEqual(ChatStore.meetingsNaming("what did isaac say", in: [issac, other]).map(\.meeting.title), ["Pilot call"])
        XCTAssertEqual(ChatStore.meetingsNaming("notes from the call with Lee", in: [issac, other]).map(\.meeting.title), ["Standup"])
        XCTAssertTrue(ChatStore.meetingsNaming("what happened this week", in: [issac, other]).isEmpty)
    }

    func testEditDistance() {
        XCTAssertEqual(ChatStore.editDistance("issac", "isaac"), 1)
        XCTAssertEqual(ChatStore.editDistance("dana", "dana"), 0)
        XCTAssertEqual(ChatStore.editDistance("", "abc"), 3)
    }

    @MainActor
    func testSearchOffReplySaysHowToTurnItOn() {
        let note = ChatStore.searchOffNote
        XCTAssertTrue(note.contains("Settings > Internet"))
        // A search request or a "don't know" about the world becomes the note.
        XCTAssertEqual(ChatStore.withSearchOffNote(question: "who is the CEO of Nvidia", answer: "```search\nNvidia CEO\n```"), note)
        // Weather or news: the reply keeps its text and gets the note after it.
        let weather = ChatStore.withSearchOffNote(question: "what's the weather in Austin today", answer: "I can't check that.")
        XCTAssertTrue(weather.hasSuffix(note))
        // Questions about your own records are left alone.
        XCTAssertEqual(ChatStore.withSearchOffNote(question: "what did we decide on pricing", answer: "You chose $14.95."), "You chose $14.95.")
    }
}
