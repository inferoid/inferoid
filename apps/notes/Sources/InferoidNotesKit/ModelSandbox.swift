import Foundation
import Darwin

/// Runs each local model server (llama-server, g13, mlx_lm) inside a macOS kernel sandbox (Seatbelt, via sandbox-exec):
/// - no network, except listening on its own port on this Mac (the app talks to it there). It cannot open any
///   connection out: not to the internet, not to other local servers, not over Unix sockets;
/// - writes only to its private temp folder and the system's per-user cache folder (Metal shader cache);
/// - cannot read your meetings, the vault, app data, or secret folders (SSH, cloud keys, Keychains, mail, browsers).
/// Fail closed: if the sandbox cannot be applied the model does not start (Settings > Internet can turn it off).
///
/// Still allowed, to be narrowed with a deny-by-default profile traced on real Macs: reading other files and talking
/// to system services over Mach IPC (Metal needs some of these).
enum ModelSandbox {
    static let tool = "/usr/bin/sandbox-exec"
    static let enabledKey = "modelSandbox.enabled"

    /// On unless the user turned it off in Settings > Internet.
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    /// Home-relative folders the model never reads. Same list as the CLI's agent sandbox (src/inferoid/sandbox.py).
    static let secretDirs = [".ssh", ".aws", ".gnupg", ".config", ".kube", ".docker", ".azure", ".netrc", ".npmrc", ".pypirc",
                             ".git-credentials", "Library/Keychains", "Library/Cookies", "Library/Mail", "Library/Messages",
                             "Library/Application Support/Google/Chrome", "Library/Application Support/Firefox",
                             "Library/Safari", "Library/Application Support/com.apple.TCC", ".inferoid/config.json",
                             ".forge-tokens", ".codex", ".openrouter-key"]

    /// Engine settings folders under the hidden ~/.config that a server may read.
    static let engineConfigDirs = [".config/g13"]

    /// The private temp folder a server may write to (HOME and TMPDIR point here).
    static func scratch(for port: Int) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("inferoid-model-\(port)", isDirectory: true)
    }

    /// The Seatbelt profile for a server listening on `port`.
    static func profile(port: Int, scratch: URL, home: URL, privateData: [URL]) -> String {
        var writable = [scratch.path]
        // The per-user cache folder holds Metal's compiled shaders. Not the per-user temp folder: TMPDIR is `scratch`.
        if let cache = userDir(_CS_DARWIN_USER_CACHE_DIR) { writable.append(cache) }
        let secrets: [String] = secretDirs.map { home.appendingPathComponent($0).path } + privateData.map(\.path)
        let engineConfigs: [String] = engineConfigDirs.map { home.appendingPathComponent($0).path }
        func paths(_ list: [String]) -> String { list.map { "(subpath \(quote(resolved($0))))" }.joined(separator: " ") }
        var rules: [String] = ["(version 1)", "(allow default)"]
        // Network: listen on this port only. No outbound rule at all: replies on accepted connections still work.
        // Never add (local ip ...) to network-outbound: with it, internet traffic got through (src/inferoid/sandbox.py).
        rules.append("(deny network*)")
        rules.append("(allow network-bind (local ip \"localhost:\(port)\"))")
        rules.append("(allow network-inbound (local ip \"localhost:\(port)\"))")
        rules.append("(deny file-write*)")
        rules.append("(allow file-write* " + paths(writable) + " (literal \"/dev/null\") (regex #\"^/dev/fd/\"))")
        rules.append("(deny file-read* " + paths(secrets) + " (regex #\"/\\.env$\") (regex #\"/\\.env\\.[^/]*$\"))")
        // Engines' own settings inside the hidden ~/.config (g13 reads ~/.config/g13/config.json at start). Later
        // rules win in Seatbelt, so this reopens only these folders.
        rules.append("(allow file-read* " + paths(engineConfigs) + ")")
        return rules.joined(separator: "\n") + "\n"
    }

    /// Wraps `process` (executable and arguments already set) so it starts inside the sandbox.
    /// Throws when sandbox-exec is missing: the caller must not start the model without it.
    static func wrap(_ process: Process, port: Int) throws {
        guard let exe = process.executableURL else { return }
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            throw NSError(domain: "Models", code: 7, userInfo: [NSLocalizedDescriptionKey:
                "The model sandbox (sandbox-exec) is missing on this Mac, so the model was not started. Turn off Settings > Internet > Model sandbox to run it without one."])
        }
        let scratch = scratch(for: port)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let home = FileManager.default.homeDirectoryForCurrentUser
        var privateData = [InferoidPaths.documents, InferoidPaths.support]
        if let vault = InferoidPaths.privateRoot { privateData.append(vault) }
        let rules = profile(port: port, scratch: scratch, home: home, privateData: privateData)
        process.arguments = ["-p", rules, exe.path] + (process.arguments ?? [])
        process.executableURL = URL(fileURLWithPath: tool)
        var env = process.environment ?? ProcessInfo.processInfo.environment
        for key in env.keys where key.hasSuffix("_proxy") || key.hasSuffix("_PROXY") || key.hasSuffix("_TOKEN") || key.hasSuffix("_API_KEY") {
            env.removeValue(forKey: key)
        }
        env["TMPDIR"] = scratch.path
        env["HF_HUB_OFFLINE"] = "1"; env["TRANSFORMERS_OFFLINE"] = "1"   // models are already on disk
        env["PYTHONDONTWRITEBYTECODE"] = "1"; env["PYTHONNOUSERSITE"] = "1"
        process.environment = env
    }

    private static func userDir(_ name: Int32) -> String? {
        let size = Darwin.confstr(name, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard Darwin.confstr(name, &buffer, size) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// Seatbelt matches real paths (/private/var/..., not /var/...). realpath, not URL.resolvingSymlinksInPath, which
    /// turns /private/var back into /var. A path that does not exist yet keeps its spelling.
    static func resolved(_ path: String) -> String {
        var real = path
        if let r = realpath(path, nil) { real = String(cString: r); free(r) }
        return real.count > 1 && real.hasSuffix("/") ? String(real.dropLast()) : real
    }

    private static func quote(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
