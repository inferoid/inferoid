import XCTest
@testable import InferoidNotesKit

final class GlossaryTests: XCTestCase {
    func testTermsSplitOnLinesAndCommasWithoutRepeats() {
        XCTAssertEqual(Prefs.glossaryTerms("pre-seed, Sunfire\n  Acme Health ;\n\nsunfire\n"), ["pre-seed", "Sunfire", "Acme Health"])
        XCTAssertEqual(Prefs.glossaryTerms(""), [])
    }

    func testGlossaryGoesToTheModelOnlyWhenSet() {
        XCTAssertEqual(Summarizer.glossaryLine([]), "")
        let line = Summarizer.glossaryLine(["pre-seed", "Sunfire"])
        XCTAssertTrue(line.contains("pre-seed, Sunfire."))
    }

    func testAGlossaryNameTheTranscriptMisheardIsKept() {
        let notes = Notes(title: "Call", summary: "We discussed the tool.",
                          topics: [Topic(heading: "Tool", points: ["It competes with Zocdoc on accuracy."])])
        let transcript = "Them: we compete with zock doc, their accuracy is bad."
        XCTAssertEqual(Grounding.check(notes, transcript: transcript, attendees: []).0.topics, [])
        XCTAssertEqual(Grounding.check(notes, transcript: transcript, attendees: ["Zocdoc"]).0.topics.first?.points,
                       ["It competes with Zocdoc on accuracy."])
    }
}
