import XCTest
@testable import InferoidNotesKit

@MainActor
final class DocumentEvidenceTests: XCTestCase {
    func testRegisteredDocumentChunksAreSearchable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "Candidate has ten years of Swift experience.".write(to: folder.appendingPathComponent("resume.txt"), atomically: true, encoding: .utf8)
        InferoidExtensions.registerDocumentFolder(folder, label: "Personal Library")
        let evidence = ChatStore.evidence(for: "what does my resume say?", history: [], meetings: [])
        XCTAssertTrue(evidence.sourceHits.contains { $0.title == "resume.txt" })
        XCTAssertTrue(evidence.text.contains("ten years of Swift experience"))
    }

    func testTheDocInLibrarySelectsTheOnlyDocumentWithoutKeywordMatch() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "A private fact with no query keyword.".write(to: folder.appendingPathComponent("only.txt"), atomically: true, encoding: .utf8)
        InferoidExtensions.registerDocumentFolder(folder, label: "Personal Library")
        let evidence = ChatStore.evidence(for: "what can you tell me about the doc in my library?", history: [], meetings: [])
        XCTAssertEqual(evidence.sourceHits.map(\.title), ["only.txt"])
    }

    func testLocalMaterialQuestionsCannotTriggerWebSearch() {
        XCTAssertTrue(ChatStore.asksAboutLocalMaterial("what can you tell me about the file I uploaded?"))
        XCTAssertTrue(ChatStore.asksAboutLocalMaterial("what does my resume say?"))
    }
}

@MainActor
final class DocumentEvidenceNoKeywordTests: XCTestCase {
    /// The owner's case: a resume whose text shares no word with "the doc in library".
    func testTheDocInLibraryReturnsTheDocumentText() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "Jane Roe. Senior Java engineer. Ten years at Acme building payment systems.".write(to: folder.appendingPathComponent("Jane Resume.txt"), atomically: true, encoding: .utf8)
        InferoidExtensions.registerDocumentFolder(folder, label: "Personal Library")
        let evidence = ChatStore.evidence(for: "what can you tell about the doc in library?", history: [], meetings: [])
        XCTAssertTrue(evidence.sourceHits.contains { $0.title == "Jane Resume.txt" })
        XCTAssertTrue(evidence.text.contains("Senior Java engineer"), evidence.text)
    }
}

@MainActor
final class WholeDocumentEvidenceTests: XCTestCase {
    /// "doc" matched "Docker", so only the Docker lines of a resume reached the model. A question about the document
    /// itself must get the whole text.
    func testDocumentQuestionGetsTheWholeDocument() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "Jane Roe\nSenior engineer at Acme, 2019-2025\nLed the payments platform\nTools: Docker, Kubernetes\nEducation: MIT"
        try text.write(to: folder.appendingPathComponent("cv.txt"), atomically: true, encoding: .utf8)
        InferoidExtensions.registerDocumentFolder(folder, label: "Personal Library")
        let evidence = ChatStore.evidence(for: "what can you tell about the doc in library?", history: [], meetings: [])
        XCTAssertTrue(evidence.text.contains("Led the payments platform"), evidence.text)
        XCTAssertTrue(evidence.text.contains("Education: MIT"), evidence.text)
    }

    func testDocumentQuestionsAreLocal() {
        for q in ["summarize the resume", "what's in this pdf?", "key terms in the contract", "what files I uploaded say"] {
            XCTAssertTrue(ChatStore.asksAboutLocalMaterial(q), q)
        }
        XCTAssertFalse(ChatStore.asksAboutLocalMaterial("who won the game last night?"))
    }
}
