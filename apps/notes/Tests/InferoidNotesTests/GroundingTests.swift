import XCTest
@testable import InferoidNotesKit

final class GroundingTests: XCTestCase {
    let oneLine = "[00:02] Me: So today we are talking about different things."

    func testFlagsInventedNames() {
        let missing = Grounding.unsupported("Project Phoenix is a new initiative to overhaul the legacy billing system.",
                                            transcript: oneLine, allowed: [])
        XCTAssertEqual(missing, ["Phoenix"])
    }

    func testKeepsNamesThatWereSaid() {
        let transcript = "[00:01] Them: Ryan here. The Northstar pilot starts in Oct, thirty days, the TVs are on-site."
        XCTAssertTrue(Grounding.unsupported("The team agreed that Ryan owns the Northstar pilot from Oct.", transcript: transcript, allowed: []).isEmpty)
        XCTAssertTrue(Grounding.unsupported("Install the TVs within 30 days; MWh costs need FTEs.", transcript: transcript, allowed: []).isEmpty)
    }

    func testCheckDropsUnsupportedPointsAndSummary() {
        let notes = Notes(title: "Project Phoenix Kickoff", summary: "The team held the Project Phoenix kickoff.",
                          key_points: ["Project Phoenix overhauls billing.", "We are talking about different things."],
                          decisions: ["The Discovery phase runs to August."], action_items: [], open_questions: [])
        let (checked, dropped) = Grounding.check(notes, transcript: oneLine, attendees: [])
        XCTAssertEqual(checked.key_points, ["We are talking about different things."])
        XCTAssertTrue(checked.decisions.isEmpty)
        XCTAssertEqual(checked.title, "Meeting notes")
        XCTAssertEqual(dropped, 3)
    }

    func testTitleCaseTitlesAndHeadingsSurvive() {
        let transcript = "[00:01] Me: Testing the new AirPods microphone with Ron. [00:09] Them: Ron here, the sound is clear."
        let notes = Notes(title: "AirPods Microphone Test With Ron", summary: "Mehran tested the new AirPods microphone with Ron.",
                          topics: [Topic(heading: "Microphone Setup Check", points: ["The sound is clear."])],
                          decisions: [], action_items: [], open_questions: [])
        let (checked, _) = Grounding.check(notes, transcript: transcript, attendees: ["Mehran"])
        XCTAssertEqual(checked.title, "AirPods Microphone Test With Ron")
        XCTAssertEqual(checked.topics.first?.heading, "Microphone Setup Check")
        // a heading naming something nobody said is still replaced
        let invented = Notes(title: "Project Phoenix Sync", summary: "", topics: [Topic(heading: "Phoenix Budget", points: ["The sound is clear."])],
                             decisions: [], action_items: [], open_questions: [])
        let (checked2, _) = Grounding.check(invented, transcript: transcript, attendees: [])
        XCTAssertEqual(checked2.title, "Meeting notes")
        XCTAssertEqual(checked2.topics.first?.heading, "Other points")
    }

    func testShortRecordingThreshold() {
        let line = Line(speaker: "Me", start: 0, end: 2, text: "So today we are talking about different things.")
        XCTAssertLessThan(Grounding.wordCount([line]), Grounding.minWords)
    }
}

final class GroundingCalendarWordTests: XCTestCase {
    func testOnlyRealMonthAndDayNamesPassUnsaid() {
        let said = "Them: we can start next week."
        XCTAssertEqual(Grounding.unsupported("We start on Tuesday in March, or Tues.", transcript: said, allowed: []), [])
        XCTAssertEqual(Grounding.unsupported("We start on Mondays.", transcript: said, allowed: []), [])
        XCTAssertEqual(Grounding.unsupported("We met Marcus from Sunfire and Junaid.", transcript: said, allowed: []),
                       ["Marcus", "Sunfire", "Junaid"])
    }
}
