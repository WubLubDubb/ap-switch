import AppKit
import Foundation

/// 7 天滚动本地诊断日志器，所有日志集中存放在 ~/Library/Logs/APSwitch/
/// 特点：
/// 1. 按天切分 JSONL 文件（apswitch-YYYY-MM-DD.jsonl），单行 JSON 方便排查与检索
/// 2. 启动与每日写入时自动删除超过 7 天的历史日志，防止磁盘膨胀
/// 3. 严格禁止记录任何 Wi-Fi 密码；卸载时可直接整目录删除，零残留
public final class RollingFileLogger: @unchecked Sendable {
    public let logDirectory: URL
    public let retentionDays: Int

    private let queue = DispatchQueue(label: "local.apswitch.logger.serial", qos: .utility)
    private let fileManager = FileManager.default
    private var lastPrunedDay: String?

    private let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public init(
        logDirectory: URL = RollingFileLogger.defaultLogDirectory,
        retentionDays: Int = 7,
        pruneOnInit: Bool = true
    ) {
        self.logDirectory = logDirectory
        self.retentionDays = max(1, retentionDays)
        if pruneOnInit {
            queue.async { [weak self] in
                self?.pruneExpiredLogsSync(referenceDate: Date())
            }
        }
    }

    public static var defaultLogDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("APSwitch", isDirectory: true)
    }

    /// 异步写入一条结构化日志（绝不传入密码）
    public func log(category: String, event: String, details: [String: String] = [:], timestamp: Date = Date()) {
        queue.async { [weak self] in
            self?.writeSync(category: category, event: event, details: details, timestamp: timestamp)
        }
    }

    /// 同步执行一次 7 天过期日志清理（同时供单元测试调用）
    public func pruneExpiredLogsSync(referenceDate: Date = Date()) {
        guard fileManager.fileExists(atPath: logDirectory.path) else { return }
        guard let files = try? fileManager.contentsOfDirectory(
            at: logDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: referenceDate)
        guard let cutoffDate = calendar.date(byAdding: .day, value: -(retentionDays - 1), to: todayStart) else {
            return
        }

        for url in files {
            let name = url.lastPathComponent
            guard name.hasPrefix("apswitch-"), name.hasSuffix(".jsonl") else { continue }
            let dayPart = String(name.dropFirst("apswitch-".count).dropLast(".jsonl".count))
            guard let fileDate = dayFormatter.date(from: dayPart) else { continue }
            if fileDate < cutoffDate {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    /// 在访达中打开日志目录（若目录尚未创建则先创建）
    @MainActor
    public func openInFinder() {
        try? FileManager.default.createDirectory(
            at: logDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        NSWorkspace.shared.open(logDirectory)
    }

    /// 清空日志目录内所有文件，但保留空目录
    public func clearAllLogs() {
        queue.sync {
            guard let files = try? fileManager.contentsOfDirectory(
                at: logDirectory,
                includingPropertiesForKeys: nil,
                options: []
            ) else {
                return
            }
            for url in files {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    /// 彻底移除整个日志目录（供一键卸载调用）
    public func removeLogDirectoryCompletely() {
        queue.sync {
            if fileManager.fileExists(atPath: logDirectory.path) {
                try? fileManager.removeItem(at: logDirectory)
            }
        }
    }

    // MARK: - 内部同步写入

    private func writeSync(category: String, event: String, details: [String: String], timestamp: Date) {
        do {
            if !fileManager.fileExists(atPath: logDirectory.path) {
                try fileManager.createDirectory(
                    at: logDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }

            let dayString = dayFormatter.string(from: timestamp)
            if lastPrunedDay != dayString {
                pruneExpiredLogsSync(referenceDate: timestamp)
                lastPrunedDay = dayString
            }

            let fileURL = logDirectory.appendingPathComponent("apswitch-\(dayString).jsonl")
            var payload: [String: Any] = [
                "time": isoFormatter.string(from: timestamp),
                "category": category,
                "event": event
            ]
            if !details.isEmpty {
                payload["details"] = details
            }

            var lineData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            lineData.append(0x0A) // 换行符

            if fileManager.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: lineData)
            } else {
                fileManager.createFile(
                    atPath: fileURL.path,
                    contents: lineData,
                    attributes: [.posixPermissions: 0o600]
                )
            }
        } catch {
            // 日志写入失败绝不影响主业务流程
        }
    }
}
