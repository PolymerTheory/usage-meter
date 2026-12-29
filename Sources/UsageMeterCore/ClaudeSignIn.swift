import Foundation

/// Outcome of looking for Claude Code's login. "Not there" and "couldn't look"
/// must stay apart: only the first means the user has to sign in again, while a
/// locked keychain or a pending access prompt is temporary and must never
/// raise a false alarm.
enum CredentialLookup<Value> {
    case found(Value)
    case notFound
    case unreadable
}

/// The cross-process lock Claude Code takes before refreshing its OAuth token.
///
/// Refresh tokens can be replaced on use, so two processes refreshing at once
/// can leave the stored login dead. Claude Code (checked against 2.1.316)
/// guards this with `proper-lockfile`-style *directories*: creating one is
/// atomic, and its mtime is the holder's heartbeat. It takes
/// `~/.claude/.oauth_refresh.lock` and then the older `~/.claude.lock`; we take
/// the same two in the same order.
final class ClaudeRefreshLock {
    /// Claude Code treats a lock as dead after 60 s. We never hold one nearly
    /// that long, and are more patient before removing somebody else's.
    static let abandonedAfter: TimeInterval = 5 * 60

    private let held: [URL]

    private init(held: [URL]) { self.held = held }

    static func acquire(home: URL, now: Date = Date()) -> ClaudeRefreshLock? {
        let claudeDir = home.appendingPathComponent(".claude")
        try? FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        // Claude Code resolves symlinks for the legacy path.
        let resolved = claudeDir.resolvingSymlinksInPath()
        let paths = [
            claudeDir.appendingPathComponent(".oauth_refresh.lock"),
            URL(fileURLWithPath: resolved.path + ".lock")
        ]
        var held: [URL] = []
        for path in paths {
            guard make(path, now: now) else {
                held.reversed().forEach { rmdir($0.path) }
                return nil
            }
            held.append(path)
        }
        return ClaudeRefreshLock(held: held)
    }

    func release() {
        held.reversed().forEach { rmdir($0.path) }
    }

    private static func make(_ url: URL, now: Date) -> Bool {
        if mkdir(url.path, 0o755) == 0 { return true }
        guard errno == EEXIST,
              let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              now.timeIntervalSince(modified) > abandonedAfter else { return false }
        // rmdir only removes an empty directory, so this can't delete data.
        return rmdir(url.path) == 0 && mkdir(url.path, 0o755) == 0
    }
}

/// Refresh tokens the server has definitively rejected, so a dead login is not
/// retried every two minutes. In memory only.
enum DeadRefreshTokens {
    private static let lock = NSLock()
    private static var tokens: Set<String> = []

    static func insert(_ token: String) {
        lock.lock(); defer { lock.unlock() }
        tokens.insert(token)
    }

    static func contains(_ token: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tokens.contains(token)
    }
}

/// Finds the `claude` command. An app started by launchd gets a bare PATH, so
/// the usual install locations are checked before asking the login shell.
public enum ClaudeCLI {
    public static func locate(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        askShell: Bool = true
    ) -> URL? {
        let candidates = [
            home.appendingPathComponent(".local/bin/claude").path,
            home.appendingPathComponent(".claude/local/claude").path,
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            home.appendingPathComponent(".npm-global/bin/claude").path
        ]
        if let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) {
            return URL(fileURLWithPath: path)
        }
        return askShell ? locateViaShell() : nil
    }

    private static func locateViaShell() -> URL? {
        let process = Process()
        let output = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lic", "command -v claude"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        defer { try? output.fileHandleForReading.close() }
        guard (try? process.run()) != nil else { return nil }
        guard finished.wait(timeout: .now() + 5) == .success else {
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        // Bounded read: `availableData` can't block on a grandchild that kept
        // the pipe open the way reading to EOF could.
        let text = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        return text.split(separator: "\n").map(String.init)
            .last { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
            .map(URL.init(fileURLWithPath:))
    }
}

/// Runs `claude auth login`, which opens the browser and listens on localhost
/// for the approval, so no terminal is needed. Claude Code stores the login
/// itself; this never sees a password or token.
public final class ClaudeSignInSession: @unchecked Sendable {
    public enum Outcome: Equatable, Sendable {
        case signedIn
        case cancelled
        case timedOut
        case failed
    }

    private let process = Process()
    private let input = Pipe()
    private let lock = NSLock()
    private var ending: Outcome?

    public init() {}

    /// Starts the login. `completion` runs exactly once, on a background queue,
    /// unless this throws.
    public func start(
        executable: URL,
        arguments: [String] = ["auth", "login", "--claudeai"],
        timeout: TimeInterval = 10 * 60,
        completion: @escaping @Sendable (Outcome) -> Void
    ) throws {
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // npm installs are scripts that need `node`, normally found alongside.
        environment["PATH"] = [
            executable.deletingLastPathComponent().path,
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ].joined(separator: ":")
        process.environment = environment
        // Held open: it offers a "paste code" prompt and could quit at EOF.
        process.standardInput = input
        // The output holds a one-time login URL, so it is not kept or logged.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [self] finished in
            lock.lock()
            let ending = self.ending
            lock.unlock()
            try? input.fileHandleForWriting.close()
            // A login that completed just as it was cancelled still counts.
            let succeeded = finished.terminationReason == .exit && finished.terminationStatus == 0
            completion(succeeded ? .signedIn : ending ?? .failed)
        }
        try process.run()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.stop(as: .timedOut)
        }
    }

    public func cancel() { stop(as: .cancelled) }

    private func stop(as outcome: Outcome) {
        lock.lock()
        defer { lock.unlock() }
        guard ending == nil, process.isRunning else { return }
        ending = outcome
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { [process] in
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }
}
