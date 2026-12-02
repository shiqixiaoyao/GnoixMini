//
//  LogStore.swift
//  GnoixMini
//
//  统一日志出口。契约层的 GnoixLogging 协议最终落在这里，
//  插件调用 context.logger.log(...) 之后，本页能立刻看到。
//

import Foundation
import Combine
import GnoixPluginKit

final class LogEntry: Identifiable {
    let id = UUID()
    let date = Date()
    let level: GnoixLogLevel
    let tag: String
    let message: String

    init(level: GnoixLogLevel, tag: String, message: String) {
        self.level = level
        self.tag = tag
        self.message = message
    }

    var levelText: String {
        switch level {
        case .info: return "INFO"
        case .warn: return "WARN"
        case .error: return "ERR "
        }
    }
}

final class LogStore: ObservableObject {
    static let shared = LogStore()

    @Published private(set) var entries: [LogEntry] = []

    /// 上限，防止插件疯狂打日志把内存打爆
    private let capacity = 3000

    private init() {}

    func append(_ message: String, level: GnoixLogLevel = .info, tag: String = "host") {
        let entry = LogEntry(level: level, tag: tag, message: message)
        if Thread.isMainThread {
            commit(entry)
        } else {
            DispatchQueue.main.async { self.commit(entry) }
        }
        // 同时写一份到系统日志，真机接控制台时能看到
        NSLog("[GnoixMini][\(tag)] \(message)")
    }

    private func commit(_ entry: LogEntry) {
        entries.append(entry)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }

    func clear() {
        entries.removeAll()
    }

    func export() -> String {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        return entries
            .map { "[\(df.string(from: $0.date))] \($0.levelText) [\($0.tag)] \($0.message)" }
            .joined(separator: "\n")
    }
}
