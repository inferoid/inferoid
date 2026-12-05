import XCTest
@testable import InferoidNotesKit

final class NotesPromptTests: XCTestCase {
    func testModelFolderFromModelName() {
        XCTAssertEqual(NotesPrompt.modelFolder("inkling:/m/brain/pack")?.path, "/m/brain/pack")
        XCTAssertEqual(NotesPrompt.modelFolder("mlx:/m/e4b")?.path, "/m/e4b")
        XCTAssertEqual(NotesPrompt.modelFolder("llama:/m/notes/model.gguf")?.path, "/m/notes")
        XCTAssertNil(NotesPrompt.modelFolder("gemma4:e4b"))
    }

    func testAPackPromptIsUsedAndTheBuiltInOneOtherwise() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(NotesPrompt.for(model: "inkling:" + dir.path), .builtIn)

        try #"{"version": "v9", "system": "Tuned rules."}"#.write(to: dir.appendingPathComponent(NotesPrompt.fileName),
                                                                 atomically: true, encoding: .utf8)
        let prompt = NotesPrompt.for(model: "inkling:" + dir.path)
        XCTAssertEqual(prompt.version, "v9")
        XCTAssertEqual(prompt.system, "Tuned rules.")
        XCTAssertEqual(prompt.hint, Summarizer.schemaHint)

        try #"{"version": "bad", "system": "  "}"#.write(to: dir.appendingPathComponent(NotesPrompt.fileName),
                                                         atomically: true, encoding: .utf8)
        XCTAssertEqual(NotesPrompt.for(model: "inkling:" + dir.path), .builtIn)
    }
}
