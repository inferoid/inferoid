import XCTest
@testable import InferoidNotesKit

final class MeetingNamesTests: XCTestCase {
    func testNamesAreCleanedAndDeduplicated() {
        XCTAssertEqual(Store.cleanNames(["  Isaac ", "isaac", "", "Me", "Dana\nLee"]), ["Isaac", "Dana Lee"])
    }

    func testOneGuestNamesTheOtherSide() {
        XCTAssertEqual(Store.otherLabel(for: ["Isaac"]), "Isaac")
        XCTAssertEqual(Store.otherLabel(for: ["Isaac", "Dana"]), "Them")
        XCTAssertEqual(Store.otherLabel(for: []), "Them")
    }

    func testAttendeesLineIsAddedReplacedAndRemoved() {
        let plain = "# Seed round\n\nSummary here.\n"
        let added = Store.withAttendeesLine(plain, ["Isaac"])
        XCTAssertEqual(added, "# Seed round\n\nAttendees: Isaac\n\nSummary here.\n")
        XCTAssertEqual(Store.withAttendeesLine(added, ["Isaac", "Dana"]), "# Seed round\n\nAttendees: Isaac, Dana\n\nSummary here.\n")
        XCTAssertEqual(Store.withAttendeesLine(added, []), plain)
    }

    func testSpeakersAreReadFromTheSavedTranscript() {
        let t = "# Transcript\n\n**[00:01] Me:** hi\n\n**[00:03] Them:** hello: there\n"
        XCTAssertEqual(Store.speakers(in: t), ["Me", "Them"])
    }

    func testSavingNamesUpdatesMetaNotesAndTranscript() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "# Transcript\n\n**[00:01] Me:** hi\n\n**[00:03] Them:** hello\n"
            .write(to: dir.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        try "# Call\n\nSummary.\n".write(to: dir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try #"{"duration_s": 60}"#.write(to: dir.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)

        let transcript = try Store.setAttendees(["Isaac"], in: dir)
        XCTAssertTrue(transcript.contains("] Isaac:** hello"))
        XCTAssertEqual(Store.attendees(in: dir), ["Isaac"])
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("notes.md"), encoding: .utf8).contains("Attendees: Isaac"))

        let renamed = try Store.setAttendees(["Isaac Chen"], in: dir)
        XCTAssertTrue(renamed.contains("] Isaac Chen:** hello"))

        let two = try Store.setAttendees(["Isaac Chen", "Dana"], in: dir)
        XCTAssertTrue(two.contains("] Them:** hello"))
        let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("meta.json"))) as? [String: Any]
        XCTAssertEqual(meta?["duration_s"] as? Int, 60)
    }

    func testNotesUseTheNamesGiven() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "# Transcript\n\n**[00:01] Me:** hi\n\n**[00:03] Them:** hello\n"
            .write(to: dir.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        try "# Call\n\n- Them's platform is done in 2 months; Them told me so.\n- Send the deck to Them (Me)\n- Themes and Memos stay.\n"
            .write(to: dir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try "{}".write(to: dir.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)

        try Store.setAttendees(["Isaac"], in: dir, meName: "Mehran")
        var notes = try String(contentsOf: dir.appendingPathComponent("notes.md"), encoding: .utf8)
        XCTAssertTrue(notes.contains("- Isaac's platform is done in 2 months; Isaac told me so."))
        XCTAssertTrue(notes.contains("- Send the deck to Isaac (Mehran)"))
        XCTAssertTrue(notes.contains("- Themes and Memos stay."))

        try Store.setAttendees(["Isaac Chen"], in: dir, meName: "Mehran")
        notes = try String(contentsOf: dir.appendingPathComponent("notes.md"), encoding: .utf8)
        XCTAssertTrue(notes.contains("- Send the deck to Isaac Chen (Mehran)"))
        XCTAssertTrue(notes.contains("Attendees: Isaac Chen\n"))
    }
}
