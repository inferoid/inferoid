import XCTest
@testable import InferoidNotesKit

/// Runs real programs inside the model sandbox and checks what the kernel lets through. macOS only.
final class ModelSandboxTests: XCTestCase {
    private var dir: URL!
    private var scratch: URL!
    private var secret: URL!
    private let port = Int.random(in: 20_000...40_000)

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ModelSandbox.tool), "no sandbox-exec")
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sbx-\(UUID().uuidString)")
        scratch = dir.appendingPathComponent("scratch"); secret = dir.appendingPathComponent("meetings")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secret, withIntermediateDirectories: true)
        try "private".write(to: secret.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
    }

    override func tearDown() { if let dir { try? FileManager.default.removeItem(at: dir) } }

    private var rules: String {
        ModelSandbox.profile(port: port, scratch: scratch, home: FileManager.default.homeDirectoryForCurrentUser, privateData: [secret])
    }

    /// Exit status and stdout of `args`, sandboxed or not.
    @discardableResult
    private func run(_ args: [String], sandboxed: Bool = true, input: String? = nil, wait: Bool = true) throws -> (Int32, String, Process) {
        let p = Process(); let out = Pipe()
        p.executableURL = URL(fileURLWithPath: sandboxed ? ModelSandbox.tool : args[0])
        p.arguments = sandboxed ? ["-p", rules] + args : Array(args.dropFirst())
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        if let input { let inPipe = Pipe(); p.standardInput = inPipe; inPipe.fileHandleForWriting.write(Data(input.utf8)); try inPipe.fileHandleForWriting.close() }
        try p.run()
        guard wait else { return (0, "", p) }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), p)
    }

    func testNoConnectionToTheInternet() throws {
        let probe = ["/usr/bin/nc", "-z", "-G", "3", "1.1.1.1", "443"]
        try XCTSkipUnless(try run(probe, sandboxed: false).0 == 0, "this machine has no internet")
        XCTAssertNotEqual(try run(probe).0, 0, "the sandboxed process reached the internet")
    }

    func testNoConnectionToOtherLocalServers() throws {
        let other = port + 1
        let (_, _, listener) = try run(["/usr/bin/nc", "-l", "127.0.0.1", String(other)], sandboxed: false, wait: false)
        defer { listener.terminate() }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertNotEqual(try run(["/usr/bin/nc", "-z", "-G", "2", "127.0.0.1", String(other)]).0, 0,
                          "the sandboxed process connected to another local server (a possible relay out)")
    }

    func testServesItsOwnPortOnThisMac() throws {
        let (_, _, server) = try run(["/usr/bin/nc", "-l", "127.0.0.1", String(port)], input: "pong\n", wait: false)
        defer { server.terminate() }
        var reply = ""
        for _ in 0..<20 where reply.isEmpty {
            Thread.sleep(forTimeInterval: 0.25)
            reply = try run(["/usr/bin/nc", "-G", "2", "-w", "2", "127.0.0.1", String(port)], sandboxed: false, input: "").1
        }
        XCTAssertEqual(reply.trimmingCharacters(in: .whitespacesAndNewlines), "pong")
    }

    func testWritesOnlyToItsScratchFolder() throws {
        XCTAssertEqual(try run(["/usr/bin/touch", scratch.appendingPathComponent("ok").path]).0, 0)
        XCTAssertNotEqual(try run(["/usr/bin/touch", dir.appendingPathComponent("outside").path]).0, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("outside").path))
    }

    func testCannotReadMeetings() throws {
        let (status, text, _) = try run(["/bin/cat", secret.appendingPathComponent("notes.md").path])
        XCTAssertNotEqual(status, 0); XCTAssertFalse(text.contains("private"))
    }

    func testProfileHidesConfigButNotEngineSettings() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let rules = ModelSandbox.profile(port: 8095, scratch: URL(fileURLWithPath: "/tmp/s"), home: home, privateData: [])
        let deny = rules.range(of: "(subpath \"/Users/someone/.config\")")!
        let allow = rules.range(of: "(subpath \"/Users/someone/.config/g13\")")!
        XCTAssertLessThan(deny.lowerBound, allow.lowerBound, "the g13 exception must come after the ~/.config deny")
    }

    func testWrapRunsTheServerThroughSandboxExec() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/local/bin/llama-server"); p.arguments = ["--port", "8090"]
        try ModelSandbox.wrap(p, port: 8090)
        XCTAssertEqual(p.executableURL?.path, ModelSandbox.tool)
        XCTAssertEqual(Array(p.arguments!.suffix(3)), ["/usr/local/bin/llama-server", "--port", "8090"])
        XCTAssertEqual(p.environment?["HF_HUB_OFFLINE"], "1")
    }
}
