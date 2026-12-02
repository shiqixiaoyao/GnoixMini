//
//  PluginLoader.swift
//  GnoixMini
//
//  .gnoixplugin 的加载链路（逐步骤都可失败，每一步都要能说出为什么）：
//
//   1. 找包          插件目录 / 宿主内嵌 framework
//   2. 读清单        manifest.json，缺失时回退到 framework 的 Info.plist
//                   （GnoixPluginID / GnoixPluginEntryClass / GnoixPluginAPIVersion）
//   3. 校验 apiVersion  必须等于宿主支持的版本，否则拒绝
//   4. 定位二进制    binaryPath → 绝对路径
//   5. 依赖预检     读 LC_LOAD_DYLIB，把 @rpath 解析成真实路径，列出缺失项
//   6. dlopen      失败时把 dlerror() 原文报出来
//   7. 入口类回调   NSClassFromString(entryClass) → +register()
//
//  第 7 步为什么要走 ObjC 运行时而不是 Swift：
//  插件与宿主是分别编译的，Swift 符号不稳定；@objc 类名查找 + 类方法调用
//  是唯一可靠的跨二进制通道，这也是上游把入口协议标成 @objc(GnoixPluginEntryPoint) 的原因。
//

import Foundation
import SwiftUI
import ObjectiveC
import GnoixPluginKit

/// 本宿主支持的契约版本（与官方 manifest 的 apiVersion 对齐）
enum PluginAPI {
    static let version = 1
}

enum PluginOrigin: String {
    case embedded = "宿主内嵌"
    case installed = "沙盒安装"
}

enum PluginLoadState: Equatable {
    case pending
    case loaded
    case failed(String)
    case skipped(String)

    var symbol: String {
        switch self {
        case .pending: return "circle.dotted"
        case .loaded: return "checkmark.seal.fill"
        case .failed: return "xmark.octagon.fill"
        case .skipped: return "pause.circle"
        }
    }

    var text: String {
        switch self {
        case .pending: return "未加载"
        case .loaded: return "已加载"
        case .failed(let r): return "失败：\(r)"
        case .skipped(let r): return "跳过：\(r)"
        }
    }

    var isLoaded: Bool { self == .loaded }
}

/// 一条依赖的解析结果
struct DependencyReport: Identifiable {
    let id = UUID()
    let raw: String
    let resolved: URL?
    let isWeak: Bool
    var isFound: Bool { resolved != nil }
}

final class PluginRecord: ObservableObject, Identifiable {
    let id: String
    let rootURL: URL
    let origin: PluginOrigin
    /// 是否允许宿主在启动时自动 dlopen。
    ///
    /// 只有本仓库自己编译、跟着 App 一起签名的插件才配 true。
    /// 第三方二进制（官方 VideoPlugin 就是）一律 false —— 理由见
    /// PluginStore.load 顶部的崩溃说明。
    let autoLoad: Bool

    @Published var name: String
    @Published var version: String
    @Published var apiVersion: Int
    @Published var entryClass: String
    @Published var binaryPath: String?
    @Published var author: String?
    @Published var details: String?

    @Published var state: PluginLoadState = .pending
    @Published var dependencies: [DependencyReport] = []
    @Published var binaryURL: URL?
    @Published var binarySigned = false
    @Published var moduleIDRegistered: String?
    @Published var timeline: [String] = []
    /// 上一次加载它时进程直接死了（没走到 dlopen 返回）
    @Published var quarantined = false

    init(id: String, rootURL: URL, origin: PluginOrigin, autoLoad: Bool,
         name: String, version: String, apiVersion: Int,
         entryClass: String, binaryPath: String?, author: String?, details: String?) {
        self.id = id
        self.rootURL = rootURL
        self.origin = origin
        self.autoLoad = autoLoad
        self.name = name
        self.version = version
        self.apiVersion = apiVersion
        self.entryClass = entryClass
        self.binaryPath = binaryPath
        self.author = author
        self.details = details
    }

    func step(_ s: String) {
        timeline.append(s)
        LogStore.shared.append("[\(id)] \(s)", level: .info, tag: "plugin")
    }
}

final class PluginStore: ObservableObject {
    static let shared = PluginStore()

    @Published private(set) var plugins: [PluginRecord] = []
    @Published private(set) var loadedCount = 0

    private var handles: [String: UnsafeMutableRawPointer] = [:]

    private init() {}

    // MARK: - 目录

    static var pluginsDirectory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Plugins", isDirectory: true)
    }

    // MARK: - 扫描 + 加载

    @MainActor
    func reloadAll() {
        plugins.removeAll()
        loadedCount = 0

        try? FileManager.default.createDirectory(
            at: Self.pluginsDirectory, withIntermediateDirectories: true
        )

        discoverEmbedded()
        discoverInstalled()

        // 按 id 稳定排序，装配 Tab 时顺序才可复现
        plugins.sort { $0.id < $1.id }

        // 上次启动留下的 guard 标记 = 那个插件把进程带走了。转成「隔离」。
        for record in plugins where crashGuardTimestamp(record.id) != nil {
            LogStore.shared.append(
                "[\(record.id)] 检测到未清除的 dlopen 标记，判定为上次加载时进程崩溃",
                level: .error, tag: "plugin"
            )
            clearCrashGuard(record.id)
            suspend(record.id)
        }

        for record in plugins {
            if isSuspended(record.id) {
                record.quarantined = true
                record.state = .skipped("上次加载时进程崩溃，已隔离。可在详情页点「强制重试」")
                record.step("崩溃隔离：上一次 dlopen 没有返回，进程被系统直接杀掉")
                continue
            }
            if record.autoLoad {
                load(record)
            } else {
                // 第三方二进制不进启动路径。宿主和它的签名主体不是同一个，
                // iOS 会在 dlopen 阶段核验失败并把整个进程杀掉 —— 这种死法
                // 在 App 内部一行 catch 都拦不住，唯一可靠的办法是不在启动时碰它。
                record.state = .pending
                record.step("等待手动加载：非宿主自编译插件，启动时不自动 dlopen")
            }
        }

        loadedCount = plugins.filter { $0.state.isLoaded }.count
        LogStore.shared.append(
            "插件扫描完成：共 \(plugins.count) 个，成功 \(loadedCount) 个",
            level: loadedCount > 0 ? .info : .warn,
            tag: "plugin"
        )
    }

    /// 手动加载 / 强制重试（用户显式点了按钮才走到这里）
    @MainActor
    func loadManually(_ record: PluginRecord) {
        resume(record.id)
        record.quarantined = false
        load(record)
        loadedCount = plugins.filter { $0.state.isLoaded }.count
    }

    // MARK: - 崩溃隔离

    // 原理很土但很有效：dlopen 之前先在 UserDefaults 里落一个标记并立即
    // 刷盘，函数返回后清掉。如果这个插件把进程带崩了，清标记那行永远执行
    // 不到，下次启动看到标记就知道「上一次是它干的」，于是不再自动加载。
    // 这是唯一能覆盖「内核 SIGKILL」这类死法的手段——那种崩溃不会抛给
    // 任何 Swift/ObjC 的 catch。

    private func crashGuardKey(_ id: String) -> String { "gnoix.dlopen.guard.\(id)" }
    private func suspendedKey(_ id: String) -> String { "gnoix.dlopen.suspended.\(id)" }

    private func crashGuardTimestamp(_ id: String) -> Double? {
        let v = UserDefaults.standard.double(forKey: crashGuardKey(id))
        return v > 0 ? v : nil
    }
    private func armCrashGuard(_ id: String) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: crashGuardKey(id))
        UserDefaults.standard.synchronize()
    }
    private func clearCrashGuard(_ id: String) {
        UserDefaults.standard.removeObject(forKey: crashGuardKey(id))
        UserDefaults.standard.synchronize()
    }
    private func suspend(_ id: String) { UserDefaults.standard.set(true, forKey: suspendedKey(id)) }
    private func resume(_ id: String) {
        UserDefaults.standard.removeObject(forKey: suspendedKey(id))
        UserDefaults.standard.removeObject(forKey: crashGuardKey(id))
    }
    func isSuspended(_ id: String) -> Bool { UserDefaults.standard.bool(forKey: suspendedKey(id)) }

    /// 宿主自己内嵌的插件：Bundle/Frameworks/*.framework，靠 Info.plist 里的 GnoixPluginID 识别
    private func discoverEmbedded() {
        let fwDir = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: fwDir, includingPropertiesForKeys: nil
        ) else { return }

        for url in items where url.pathExtension == "framework" {
            let plistURL = url.appendingPathComponent("Info.plist")
            guard let plistData = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(
                    from: plistData, options: [], format: nil) as? [String: Any]
            else { continue }

            // 契约层自己的 framework 没有这个键，会被自然排除
            guard let pluginID = plist["GnoixPluginID"] as? String else { continue }

            let exe = (plist["CFBundleExecutable"] as? String) ?? url.deletingPathExtension().lastPathComponent
            let autoLoad = (plist["GnoixPluginAutoLoad"] as? Bool) ?? false
            let record = PluginRecord(
                id: pluginID,
                rootURL: url.deletingLastPathComponent(),
                origin: .embedded,
                autoLoad: autoLoad,
                name: (plist["GnoixPluginName"] as? String) ?? pluginID,
                version: (plist["CFBundleShortVersionString"] as? String) ?? "?",
                apiVersion: (plist["GnoixPluginAPIVersion"] as? Int) ?? 1,
                entryClass: (plist["GnoixPluginEntryClass"] as? String) ?? "",
                binaryPath: "\(url.lastPathComponent)/\(exe)",
                author: nil,
                details: autoLoad
                    ? "内嵌于宿主 Bundle，随 App 一起签名，启动时自动加载"
                    : "内嵌于宿主 Bundle，但未声明 GnoixPluginAutoLoad，需手动加载"
            )
            plugins.append(record)
        }
    }

    /// 沙盒里用户导入的插件：Documents/Plugins/<目录>/manifest.json
    private func discoverInstalled() {
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: Self.pluginsDirectory, includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return }

        for dir in dirs {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestURL) else { continue }
            guard let manifest = try? JSONDecoder().decode(GnoixPluginManifest.self, from: data) else {
                LogStore.shared.append("\(dir.lastPathComponent): manifest.json 解析失败", level: .warn, tag: "plugin")
                continue
            }
            let record = PluginRecord(
                id: manifest.id,
                rootURL: dir,
                origin: .installed,
                autoLoad: false,
                name: manifest.name,
                version: manifest.version,
                apiVersion: manifest.apiVersion,
                entryClass: manifest.entryClass,
                binaryPath: manifest.binaryPath,
                author: manifest.author,
                details: manifest.details
            )
            plugins.append(record)
        }
    }

    // MARK: - 单插件加载

    @MainActor
    private func load(_ record: PluginRecord) {
        record.state = .pending
        record.timeline.removeAll()

        // 步骤 1：清单已就绪
        record.step("清单：\(record.name) v\(record.version)，apiVersion=\(record.apiVersion)，entryClass=\(record.entryClass)")

        // 步骤 3：契约版本
        guard record.apiVersion == PluginAPI.version else {
            record.state = .skipped("apiVersion \(record.apiVersion) 与宿主 \(PluginAPI.version) 不符")
            record.step("拒绝加载：契约版本不匹配")
            return
        }
        guard !record.entryClass.isEmpty else {
            record.state = .failed("manifest 未声明 entryClass")
            return
        }

        // 步骤 4：定位二进制
        let relative = record.binaryPath ?? "\(record.name).framework/\(record.name)"
        let binaryURL = record.rootURL.appendingPathComponent(relative)
        record.binaryURL = binaryURL

        guard FileManager.default.fileExists(atPath: binaryURL.path) else {
            record.state = .failed("找不到二进制：\(relative)")
            record.step("二进制不存在：\(binaryURL.path)")
            return
        }

        // 步骤 5：依赖预检
        let searchRoots = dependencySearchRoots(for: record)
        if let info = MachOInspector.inspect(url: binaryURL) {
            record.binarySigned = info.hasCodeSignature
            record.dependencies = info.dylibs.map { dep in
                let resolved = MachOInspector.resolve(
                    dep.path,
                    searchRoots: searchRoots,
                    rpaths: info.rpaths + ["@executable_path/Frameworks"]
                )
                return DependencyReport(raw: dep.path, resolved: resolved, isWeak: dep.isWeak)
            }
            let missing = record.dependencies.filter { !$0.isFound && !$0.isWeak }
            record.step("架构 \(info.archName)，依赖 \(info.dylibs.count) 个，缺失 \(missing.count) 个，已签名=\(info.hasCodeSignature)")
            if !missing.isEmpty {
                for m in missing {
                    record.step("缺失依赖：\(m.raw)")
                }
            }
        } else {
            record.step("二进制不是 Mach-O，无法预检依赖")
        }

        // 步骤 6：dlopen
        // 从这一行起进程可能再也回不来（未签名镜像会被内核直接杀掉），
        // 所以先把「我正在加载 X」落盘，作为下一次启动的线索。
        setenv("DYLD_PRINT_LIBRARIES", "0", 1) // 保持输出干净
        armCrashGuard(record.id)
        guard let handle = openBinary(at: binaryURL, record: record) else {
            clearCrashGuard(record.id)
            return
        }
        handles[record.id] = handle

        // 步骤 7：入口类 + register()
        guard registerEntryClass(record) else {
            clearCrashGuard(record.id)
            return
        }
        clearCrashGuard(record.id)

        record.state = .loaded
        record.step("register() 返回，模块已登记进 ModuleRegistry")
    }

    private func openBinary(at url: URL, record: PluginRecord) -> UnsafeMutableRawPointer? {
        dlerror() // 清空历史错误

        if let h = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) {
            record.step("dlopen(RTLD_NOW|RTLD_LOCAL) 成功")
            return h
        }
        let firstError = dlerror().map { String(cString: $0) } ?? "unknown"
        record.step("dlopen(RTLD_NOW|RTLD_LOCAL) 失败：\(firstError)")

        // LOCAL 失败常见于 Swift 运行时符号需要全局可见，换 GLOBAL 再试
        dlerror()
        if let h = dlopen(url.path, RTLD_NOW | RTLD_GLOBAL) {
            record.step("dlopen(RTLD_NOW|RTLD_GLOBAL) 成功")
            return h
        }
        let secondError = dlerror().map { String(cString: $0) } ?? "unknown"
        record.step("dlopen(RTLD_NOW|RTLD_GLOBAL) 失败：\(secondError)")

        record.state = .failed(secondError)
        return nil
    }

    @MainActor
    private func registerEntryClass(_ record: PluginRecord) -> Bool {
        guard let anyClass = NSClassFromString(record.entryClass) else {
            record.state = .failed("dlopen 成功但找不到类 \(record.entryClass)")
            record.step("NSClassFromString 返回 nil：类名与 @objc 名不一致，或该类没被链接进二进制")
            return false
        }

        let selector = NSSelectorFromString("register")
        guard let method = class_getClassMethod(anyClass, selector) else {
            record.state = .failed("类 \(record.entryClass) 没有实现 +register")
            record.step("找不到类方法 +register：入口类未遵循 GnoixPluginEntryPoint")
            return false
        }

        let imp = method_getImplementation(method)
        typealias RegisterFn = @convention(c) (AnyObject, Selector) -> Void
        let fn = unsafeBitCast(imp, to: RegisterFn.self)

        let before = ModuleRegistry.shared.sortedModules.map(\.id)
        fn(anyClass, selector)
        let after = ModuleRegistry.shared.sortedModules.map(\.id)

        let added = after.filter { !before.contains($0) }
        if let newID = added.first {
            record.moduleIDRegistered = newID
            record.step("新增模块：\(newID)")
        } else if let own = ModuleRegistry.shared.module(id: record.id) {
            record.moduleIDRegistered = own.id
            record.step("模块 \(own.id) 已在注册表中（可能同名覆盖）")
        } else {
            record.step("register() 执行完毕，但注册表没有新增模块")
        }
        return true
    }

    private func dependencySearchRoots(for record: PluginRecord) -> [URL] {
        var roots: [URL] = []
        // 插件内部私有依赖
        if let binaryURL = record.binaryURL {
            roots.append(binaryURL.deletingLastPathComponent().appendingPathComponent("Frameworks"))
        }
        roots.append(record.rootURL.appendingPathComponent("Frameworks"))
        // 宿主自己的 Frameworks（Kingfisher / GnoixPluginKit 在这里）
        roots.append(Bundle.main.bundleURL.appendingPathComponent("Frameworks"))
        return roots
    }

    // MARK: - 安装 / 卸载

    /// 从 .gnoixplugin（ZIP）安装到沙盒
    @discardableResult
    /// 找到真正含 manifest.json 的那一层。
    /// 「文件」App 解压后常见两种形状：包目录直接是根，或者外面还套一层同名目录。
    private func manifestRoot(in dir: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) {
            return dir
        }
        let subs = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for sub in subs {
            let isDir = (try? sub.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            if fm.fileExists(atPath: sub.appendingPathComponent("manifest.json").path) {
                return sub
            }
        }
        throw NSError(domain: "GnoixMini", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "目录里找不到 manifest.json，不是合法的 .gnoixplugin"
        ])
    }

    func install(from zipURL: URL) throws -> PluginRecord {
        // iOS 的「文件」App 会把某些归档自动解成同名文件夹。用户看到的
        // 「VideoPlugin.gnoixplugin」因此可能不是 ZIP 而是目录 —— 这时候
        // 走目录安装分支，而不是拿 Data(contentsOf:) 去读一个目录。
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: zipURL.path, isDirectory: &isDirectory)

        // 先解到临时目录，读 manifest 拿到 id 后再落到正式目录
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("gnoix-install-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        if isDirectory.boolValue {
            let fm = FileManager.default
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            let source = try manifestRoot(in: zipURL)
            let items = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            for item in items {
                try fm.copyItem(at: item, to: tmp.appendingPathComponent(item.lastPathComponent))
            }
        } else {
            let data = try Data(contentsOf: zipURL)
            let archive = try ZipArchive(data: data)
            let entries = try archive.entries()

            guard entries.contains(where: { $0.path == "manifest.json" && !$0.isDirectory }) else {
                throw NSError(domain: "GnoixMini", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "包里没有 manifest.json，不是合法的 .gnoixplugin"
                ])
            }
            try archive.extractAll(to: tmp)
        }

        let manifestData = try Data(contentsOf: tmp.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(GnoixPluginManifest.self, from: manifestData)

        let dest = Self.pluginsDirectory.appendingPathComponent(manifest.id, isDirectory: true)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.createDirectory(at: Self.pluginsDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: tmp, to: dest)

        LogStore.shared.append(
            "已安装 \(manifest.name) v\(manifest.version) → \(dest.lastPathComponent)",
            level: .info, tag: "plugin"
        )
        return PluginRecord(
            id: manifest.id, rootURL: dest, origin: .installed, autoLoad: false,
            name: manifest.name, version: manifest.version,
            apiVersion: manifest.apiVersion, entryClass: manifest.entryClass,
            binaryPath: manifest.binaryPath, author: manifest.author, details: manifest.details
        )
    }

    @MainActor
    func uninstall(_ record: PluginRecord) throws {
        guard record.origin == .installed else { return }
        if let h = handles.removeValue(forKey: record.id) {
            dlclose(h)
        }
        ModuleRegistry.shared.unregister(id: record.id)
        try FileManager.default.removeItem(at: record.rootURL)
        plugins.removeAll { $0.id == record.id }
        LogStore.shared.append("已卸载 \(record.name)", level: .warn, tag: "plugin")
    }
}
