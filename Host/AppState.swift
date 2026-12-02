//
//  AppState.swift
//  GnoixMini
//
//  启动编排。顺序不能乱：
//      host.ready → router.installed → plugins.loaded → root.mounted
//  插件必须在构建 UI 之前完成 register()，否则 ModuleRegistry 里没有它，
//  装配层拿到的模块列表就是空的。
//
//  每一步都写进 Documents/launch.phase.txt。这是 CI 在模拟器里判断
//  「真的启动过、且走到哪一步」的唯一通道（真机日志拿不到）。
//

import Foundation
import SwiftUI
import Combine
import GnoixPluginKit

@MainActor
final class AppState: ObservableObject {

    enum Phase: String {
        case appInit      = "app.init"
        case hostReady    = "host.ready"
        case routerReady  = "router.ready"
        case pluginsReady = "plugins.ready"
        case bootDone     = "boot.done"
    }

    @Published private(set) var phase: Phase = .appInit
    @Published private(set) var bootError: String?
    @Published private(set) var moduleIDs: [String] = []
    @Published private(set) var pluginSummary = ""
    /// 上一次进程没走到 boot.done 就没了
    @Published private(set) var previousRunCrashed = false

    private var phaseLog: [String] = []

    /// 启动编排放在 init 里，而不是 .task 里。
    ///
    /// 之前放在 `.task` 是个真实的坑：`.task` 在第一帧渲染之后才跑，那时
    /// TabView 已经按「0 个模块」建好了树；插件 register() 完成后再突然多出
    /// 一个模块，Tab 数量在运行时变化，SwiftUI 会重建整棵树，轻则状态丢失，
    /// 重则直接崩。装配层要的是「UI 出现之前注册表就绪」，那就必须在 init 里跑完。
    init() {
        // 必须在 mark() 覆写 launch.phase.txt 之前读，否则线索就没了
        previousRunCrashed = CrashTrap.previousRunCrashed()
        bootstrap()
    }

    // MARK: - 启动

    func bootstrap() {
        mark(.appInit, "GnoixMini 启动")
        if previousRunCrashed {
            LogStore.shared.append(
                "上一次启动未走到 boot.done，具体死因见「日志 → 崩溃现场」",
                level: .error, tag: "boot"
            )
        }

        // 宿主服务先就位，插件 register() 时才拿得到上下文
        installRouter()
        mark(.hostReady, "宿主服务注册完成（偏好/主题/存储/网络/日志）")

        // 契约版本自检
        let kitVersion = (Bundle(identifier: "cn.oily.gnoix.pluginkit")?
            .infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        LogStore.shared.append(
            "契约版本 apiVersion=\(PluginAPI.version)，GnoixPluginKit \(kitVersion)",
            level: .info, tag: "host"
        )

        // 扫描 + 加载插件（内嵌 + 沙盒）
        PluginStore.shared.reloadAll()
        let all = PluginStore.shared.plugins
        let loaded = all.filter { $0.state.isLoaded }
        let isolated = all.filter(\.quarantined)
        pluginSummary = isolated.isEmpty
            ? "\(loaded.count)/\(all.count)"
            : "\(loaded.count)/\(all.count)（隔离 \(isolated.count)）"
        mark(.pluginsReady, "插件加载完成：\(pluginSummary)")

        // 模块装配
        let modules = ModuleRegistry.shared.sortedModules
        moduleIDs = modules.map(\.id)
        LogStore.shared.append("装配模块：\(moduleIDs.joined(separator: ", "))", level: .info, tag: "host")

        mark(.bootDone, "boot.done.modules=\(moduleIDs.count)")
    }

    private func installRouter() {
        GnoixRouterAccess.router = HostRouter.shared
        // 契约层自带的 NetworkMonitor 需要被 touch 一次才会开始监听
        _ = NetworkMonitor.shared
        mark(.routerReady, "GnoixRouterAccess.router 已注入")
    }

    private func mark(_ p: Phase, _ note: String) {
        phase = p
        let line = "\(Date().timeIntervalSince1970) \(p.rawValue) \(note)"
        phaseLog.append(line)
        LogStore.shared.append(note, level: .info, tag: "boot")
        flushPhaseFile()
    }

    /// 每一步都覆盖写，最后一行永远是当前进度
    private func flushPhaseFile() {
        let url = Documents.directory.appendingPathComponent("launch.phase.txt")
        try? phaseLog.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - 模块生命周期

    /// 取模块实例并派发激活回调。实例由 ModuleRegistry 缓存，
    /// 这里不持有强引用，避免和注册表的生命周期打架。
    func moduleInstance(id: String) -> GnoixModule? {
        ModuleRegistry.shared.instance(for: id)
    }

    func activate(id: String) {
        ModuleRegistry.shared.notifyActivated(id: id)
    }

    func deactivate(id: String) {
        ModuleRegistry.shared.notifyDeactivated(id: id)
    }

    func rootView(for id: String) -> AnyView {
        guard let module = ModuleRegistry.shared.instance(for: id) else {
            return AnyView(MissingModuleView(id: id))
        }
        return module.makeRootView(context: ContextFactory.make(moduleID: id))
    }

    func reloadPlugins() {
        ModuleRegistry.shared.releaseAllInstances()
        PluginStore.shared.reloadAll()
        let all = PluginStore.shared.plugins
        let loaded = all.filter { $0.state.isLoaded }
        let isolated = all.filter(\.quarantined)
        pluginSummary = isolated.isEmpty
            ? "\(loaded.count)/\(all.count)"
            : "\(loaded.count)/\(all.count)（隔离 \(isolated.count)）"
        moduleIDs = ModuleRegistry.shared.sortedModules.map(\.id)
        previousRunCrashed = false
    }
}

struct MissingModuleView: View {
    let id: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("模块未就绪").font(.headline)
            Text("注册表里没有 \(id) 的实例。插件可能加载失败，去「插件」页看诊断。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
