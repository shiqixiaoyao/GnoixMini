//
//  HostServices.swift
//  GnoixMini
//
//  契约层只给了协议，谁来干活是宿主的事。
//  这五个实现就是「微内核」的全部义务：
//      GnoixPreferencesProviding / GnoixThemeProviding /
//      GnoixStorageProviding     / GnoixNetworkMonitoring / GnoixLogging
//
//  插件拿到 GnoixModuleContext 之后，所有副作用都必须经过这里，
//  不允许它自己摸 UIApplication 或全局单例。
//

import Foundation
import SwiftUI
import UIKit
import Combine
import GnoixPluginKit

// MARK: - 偏好

final class PreferencesStore: GnoixPreferencesProviding {
    static let shared = PreferencesStore()
    private let defaults = UserDefaults.standard
    private init() {}

    func bool(forKey key: String) -> Bool { defaults.bool(forKey: key) }
    func integer(forKey key: String) -> Int { defaults.integer(forKey: key) }
    func string(forKey key: String) -> String? { defaults.string(forKey: key) }
    func object(forKey key: String) -> Any? { defaults.object(forKey: key) }
    func set(_ value: Any?, forKey key: String) { defaults.set(value, forKey: key) }
    func removeObject(forKey key: String) { defaults.removeObject(forKey: key) }
}

// MARK: - 主题

@MainActor
final class ThemeProvider: GnoixThemeProviding {
    static let shared = ThemeProvider()
    private init() {}

    var accentColor: Color { .accentColor }
    var cardCornerRadius: CGFloat { 12 }
    var isDarkMode: Bool {
        UITraitCollection.current.userInterfaceStyle == .dark
    }
}

// MARK: - 存储

final class StorageProvider: GnoixStorageProviding {
    let moduleID: String
    private let fm = FileManager.default

    init(moduleID: String) {
        self.moduleID = moduleID
        try? fm.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    var dataDirectory: URL {
        let base = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Modules/\(moduleID)", isDirectory: true)
    }

    var cacheDirectory: URL {
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Modules/\(moduleID)", isDirectory: true)
    }

    func currentUsageBytes() -> Int64 {
        Self.directorySize(dataDirectory) + Self.directorySize(cacheDirectory)
    }

    func clearCache() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: cacheDirectory.path) {
            try fm.removeItem(at: cacheDirectory)
        }
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in en {
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        return total
    }
}

// MARK: - 网络

@MainActor
final class NetworkAdapter: GnoixNetworkMonitoring {
    static let shared = NetworkAdapter()
    private init() {}

    var isConnected: Bool { NetworkMonitor.shared.isConnected }
    var isWiFi: Bool { NetworkMonitor.shared.isOnWiFi }
}

// MARK: - 日志

final class LoggerAdapter: GnoixLogging {
    let tag: String
    init(tag: String = "plugin") { self.tag = tag }

    func log(_ message: String, level: GnoixLogLevel, tag: String) {
        LogStore.shared.append(message, level: level, tag: tag.isEmpty ? self.tag : tag)
    }
}

// MARK: - 宿主路由

@MainActor
final class HostRouter: GnoixHostRouting {
    static let shared = HostRouter()
    private init() {}

    /// 由插件页负责跳转，这里只记录意图（本宿主没有搜索/历史这类全局界面）
    weak var uiBridge: HostRouterBridge?

    func requestSearch() {
        LogStore.shared.append("插件请求打开搜索", level: .info, tag: "router")
        uiBridge?.hostWantsSearch()
    }

    func requestHistory() {
        LogStore.shared.append("插件请求打开历史", level: .info, tag: "router")
        uiBridge?.hostWantsHistory()
    }

    func contentDidLoad(moduleID: String) {
        LogStore.shared.append("模块 \(moduleID) 内容已加载", level: .info, tag: "router")
    }

    func requestSettings() {
        LogStore.shared.append("插件请求打开设置", level: .info, tag: "router")
        uiBridge?.hostWantsSettings()
    }
}

@MainActor
protocol HostRouterBridge: AnyObject {
    func hostWantsSearch()
    func hostWantsHistory()
    func hostWantsSettings()
}

// MARK: - 上下文工厂

enum ContextFactory {
    @MainActor
    static func make(moduleID: String) -> GnoixModuleContext {
        GnoixModuleContext(
            moduleID: moduleID,
            preferences: PreferencesStore.shared,
            theme: ThemeProvider.shared,
            storage: StorageProvider(moduleID: moduleID),
            network: NetworkAdapter.shared,
            logger: LoggerAdapter()
        )
    }
}
