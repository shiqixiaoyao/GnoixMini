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

    private var phaseLog: [String] = []

    // MARK: - 启动

    func bootstrap() {
        mark(.appInit, "GnoixMini 启动")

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
        let loaded = PluginStore.shared.plugins.filter { $0.state.isLoaded }
        pluginSummary = "\(loaded.count)/\(PluginStore.shared.plugins.count)"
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
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("launch.phase.txt")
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
        let loaded = PluginStore.shared.plugins.filter { $0.state.isLoaded }
        pluginSummary = "\(loaded.count)/\(PluginStore.shared.plugins.count)"
        moduleIDs = ModuleRegistry.shared.sortedModules.map(\.id)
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
