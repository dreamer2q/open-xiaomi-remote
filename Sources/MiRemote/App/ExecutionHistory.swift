import Foundation
import Darwin

struct VoiceRunInput: Sendable, Equatable {
    var rawTranscript: String?
    var refinedTranscript: String?
    var asrLatencyMs: Int?
}

struct ExecutionRun: Sendable {
    let id = UUID()
    let startedAt = Date()
    let target: VoiceTarget
    var finalInput: String
    var voice = VoiceRunInput()
    var attachedContextApp: String?
    var contextNeed: ScreenContext.Need?
}

struct ExecutionRecord: Codable, Equatable, Identifiable, Sendable {
    enum Target: String, Codable, Sendable {
        case desktop, friday, twin, currentWindow, webhook

        init(_ target: VoiceTarget) {
            switch target {
            case .desktopAgent: self = .desktop
            case .friday: self = .friday
            case .twin: self = .twin
            case .window: self = .currentWindow
            case .customWebhook: self = .webhook
            }
        }

        var title: String {
            switch self {
            case .desktop: return VoiceTarget.desktopAgent.displayName
            case .friday: return VoiceTarget.friday.displayName
            case .twin: return VoiceTarget.twin.displayName
            case .currentWindow: return VoiceTarget.window.displayName
            case .webhook: return VoiceTarget.customWebhook.displayName
            }
        }
    }

    enum Status: String, Codable, Sendable { case success, error }

    let id: UUID
    let timestamp: String
    let target: Target
    let rawTranscript: String?
    let refinedTranscript: String?
    let finalInput: String
    let resultText: String
    let status: Status
    let errorMessage: String?
    let asrLatencyMs: Int?
    let elapsedMs: Int
    let attachedContextApp: String?
    let contextNeed: String?
}

/// The JSONL is the source of truth; Markdown is a human-readable copy.
final class ExecutionHistory: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/OpenXiaomiRemote/history", isDirectory: true)) {
        self.directory = directory
    }

    func prepareDirectory() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    func append(_ run: ExecutionRun, result: String, error: String? = nil, elapsedMs: Int? = nil,
                secrets: [String] = []) throws {
        func redact(_ text: String) -> String { Self.redact(text, secrets: secrets) }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let record = ExecutionRecord(
            id: run.id, timestamp: formatter.string(from: run.startedAt), target: .init(run.target),
            rawTranscript: run.voice.rawTranscript.map(redact), refinedTranscript: run.voice.refinedTranscript.map(redact),
            finalInput: redact(run.finalInput), resultText: redact(result), status: error == nil ? .success : .error,
            errorMessage: error.map(redact), asrLatencyMs: run.voice.asrLatencyMs,
            elapsedMs: elapsedMs ?? max(0, Int(Date().timeIntervalSince(run.startedAt) * 1000)),
            attachedContextApp: run.attachedContextApp.map(redact), contextNeed: run.contextNeed?.rawValue)
        var line = try JSONEncoder().encode(record)
        line.append(0x0A)
        let day = String(record.timestamp.prefix(10))
        let markdown = "\n\n" + """
        ## \(record.timestamp) — \(record.target.title) · \(record.status == .success ? "成功" : "失败")

        输入：

        \(Self.markdownBlock(record.finalInput))

        结果：

        \(Self.markdownBlock(record.resultText.isEmpty ? (record.errorMessage ?? "无返回内容") : record.resultText))

        """ + (record.errorMessage.map { $0 != record.resultText ? "\n错误：\n\n\(Self.markdownBlock($0))\n" : "" } ?? "")

        lock.lock(); defer { lock.unlock() }
        try prepareDirectory()
        try append(line, to: "runs.jsonl")
        try append(Data(markdown.utf8), to: "\(day).md")
    }

    /// Reverse append order; incomplete/malformed lines are not returned as records.
    func recent(limit: Int = 10) throws -> [ExecutionRecord] {
        lock.lock(); defer { lock.unlock() }
        guard limit > 0 else { return [] }
        let data: Data
        do {
            data = try Data(contentsOf: directory.appendingPathComponent("runs.jsonl"), options: .mappedIfSafe)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        let decoder = JSONDecoder()
        var records: [ExecutionRecord] = []
        var seen: Set<UUID> = []
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return [] }
        for line in data[...lastNewline].split(separator: 0x0A).reversed() {
            if let record = try? decoder.decode(ExecutionRecord.self, from: line), seen.insert(record.id).inserted {
                records.append(record)
                if records.count == limit { break }
            }
        }
        return records
    }

    private func append(_ data: Data, to name: String) throws {
        let fd = open(directory.appendingPathComponent(name).path, O_CREAT | O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(fd) }
        var info = stat()
        guard flock(fd, LOCK_EX) == 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, fchmod(fd, 0o600) == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        var oldSize = lseek(fd, 0, SEEK_END)
        guard oldSize >= 0 else { throw CocoaError(.fileWriteUnknown) }
        // A killed writer may leave a partial last line. Don't attach the next record to it.
        if name == "runs.jsonl", oldSize > 0 {
            var byte: UInt8 = 0
            while oldSize > 0 {
                guard pread(fd, &byte, 1, oldSize - 1) == 1 else { throw CocoaError(.fileWriteUnknown) }
                if byte == 0x0A { break }
                oldSize -= 1
            }
            if oldSize < info.st_size, ftruncate(fd, oldSize) != 0 { throw CocoaError(.fileWriteUnknown) }
        }
        let count = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == data.count else {
            if count > 0 { _ = ftruncate(fd, oldSize) }
            throw CocoaError(.fileWriteUnknown)
        }
        guard fsync(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func markdownBlock(_ text: String) -> String {
        text.components(separatedBy: .newlines).map { "    " + $0 }.joined(separator: "\n")
    }

    private static let secretPatterns: [NSRegularExpression] = [
        // Entire header values, including cookie pairs, quoted JSON and Basic auth.
        #"(?im)\b(?:proxy[-_])?authorization["']?\s*[:=][^\r\n]*"#,
        #"(?im)\b(?:set[-_])?cookies?["']?\s*[:=][^\r\n]*"#,
        #"(?im)\b(?:[-\w]*token|[-\w]*api[-_ ]?key|password|passwd|client[-_ ]?secret)["']?\s*[:=][^\r\n]*"#,
        #"(?i)\b(?:bearer|basic)\s+[a-z0-9_~+./=-]+"#,
        #"\b(?:sk-[\w-]{12,}|gh[pousr]_[\w]{12,}|github_pat_[\w]{12,}|eyJ[\w-]+\.[\w-]+\.[\w-]+)"#,
        #"(?i)(?<=://)[^/\s@]+@"#,
        #"(?s)-----BEGIN [^-\r\n]*PRIVATE KEY-----.*?(?:-----END [^-\r\n]*PRIVATE KEY-----|\z)"#
    ].map { try! NSRegularExpression(pattern: $0) }

    static func environmentSecrets() -> [String] {
        ProcessInfo.processInfo.environment.compactMap { name, value in
            let key = name.uppercased()
            return ["_TOKEN", "_API_KEY", "_SECRET", "_PASSWORD", "_COOKIE"].contains(where: { key.hasSuffix($0) })
                || ["TOKEN", "API_KEY", "COOKIE", "AUTHORIZATION"].contains(key) ? value : nil
        }
    }

    static func redact(_ raw: String, secrets: [String]) -> String {
        var text = raw
        for secret in Set(secrets).sorted(by: { $0.count > $1.count }) where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "[已隐藏]")
        }
        for regex in secretPatterns {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                  withTemplate: "[已隐藏]")
        }
        return text
    }
}
