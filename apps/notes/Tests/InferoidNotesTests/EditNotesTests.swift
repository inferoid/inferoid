import XCTest
@testable import InferoidNotesKit

final class EditNotesTests: XCTestCase {
    func testSavingEditedNotesKeepsTheModelVersionAndMarksTheEdit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "# Call\n\nThey are raising a pre C round.\n".write(to: dir.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try #"{"title": "Call"}"#.write(to: dir.appendingPathComponent("notes.json"), atomically: true, encoding: .utf8)
        try #"{"duration_s": 60}"#.write(to: dir.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)

        try Store.saveNotes("# Call\n\nThey are raising a pre-seed round.\n", in: dir)

        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("notes.md"), encoding: .utf8),
                       "# Call\n\nThey are raising a pre-seed round.\n")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("notes.json"), encoding: .utf8), #"{"title": "Call"}"#)
        let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("meta.json"))) as? [String: Any]
        XCTAssertEqual(meta?["duration_s"] as? Int, 60)
        XCTAssertNotNil(meta?["notes_edited"] as? String)
    }
}
