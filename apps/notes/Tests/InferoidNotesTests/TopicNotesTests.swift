import XCTest
@testable import InferoidNotesKit

final class TopicNotesTests: XCTestCase {
    func testOldNotesWithoutTopicsStillLoad() throws {
        let old = #"{"title": "Call", "summary": "S.", "key_points": ["A"], "decisions": [], "action_items": [], "open_questions": []}"#
        let n = try JSONDecoder().decode(Notes.self, from: Data(old.utf8))
        XCTAssertEqual(n.key_points, ["A"])
        XCTAssertTrue(n.topics.isEmpty)
    }

    func testModelReplyWithTopicsLoads() throws {
        let reply = #"{"title": "Pilot plan", "summary": "S.", "topics": [{"heading": "Pricing", "points": ["$24.95 per seat"]}], "decisions": [], "action_items": [{"task": "Send deck", "owner": "Me", "due": ""}], "open_questions": []}"#
        let n = try JSONDecoder().decode(Notes.self, from: Data(reply.utf8))
        XCTAssertEqual(n.topics, [Topic(heading: "Pricing", points: ["$24.95 per seat"])])
        XCTAssertTrue(n.key_points.isEmpty)
    }

    func testTopicsAreSectionsInTheMarkdown() {
        let n = Notes(title: "Pilot plan", summary: "They agreed a pilot.",
                      topics: [Topic(heading: "Pricing", points: ["$24.95 per seat"]), Topic(heading: "Timeline", points: ["Starts in March"])],
                      action_items: [ActionItem(task: "Send deck", owner: "Me")])
        let md = notesMarkdown(n, layout: .standard)
        XCTAssertTrue(md.contains("\n## Pricing\n- $24.95 per seat\n\n## Timeline\n- Starts in March\n"))
        XCTAssertFalse(md.contains("Key points"))
        XCTAssertLessThan(md.range(of: "They agreed a pilot.")!.lowerBound, md.range(of: "## Pricing")!.lowerBound)
        XCTAssertLessThan(md.range(of: "## Timeline")!.lowerBound, md.range(of: "## Decisions")!.lowerBound)
    }

    func testASavedLayoutGetsTopicsUnderTheSummary() {
        var layout = NoteLayout()
        layout.order = [.actionItems, .summary, .keyPoints, .decisions, .openQuestions]
        XCTAssertEqual(layout.visible, [.actionItems, .summary, .topics, .keyPoints, .decisions, .openQuestions])
        layout.hidden = [.topics]
        XCTAssertFalse(layout.visible.contains(.topics))
    }

    func testGroundingDropsMadeUpPointsAndEmptyTopics() {
        let n = Notes(title: "Call", summary: "We talked about pricing.",
                      topics: [Topic(heading: "Pricing", points: ["The price is per seat.", "It matches Project Phoenix."]),
                               Topic(heading: "Other", points: ["Talked with Zebulon about it."])])
        let (checked, dropped) = Grounding.check(n, transcript: "Me: the price is per seat. Them: pricing sounds fine.", attendees: [])
        XCTAssertEqual(checked.topics, [Topic(heading: "Pricing", points: ["The price is per seat."])])
        XCTAssertEqual(dropped, 2)
    }

    func testNotesStreamInWithTopics() {
        let partial = #"{"title": "Pilot plan", "summary": "S.", "topics": [{"heading": "Pricing", "points": ["$24.95 per se"#
        let n = partialNotes(partial)
        XCTAssertEqual(n?.topics.first?.heading, "Pricing")
        XCTAssertEqual(n?.topics.first?.points, ["$24.95 per se"])
    }
}
