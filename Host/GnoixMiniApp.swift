//
//  GnoixMiniApp.swift
//  GnoixMini
//

import SwiftUI
import GnoixPluginKit

@main
struct GnoixMiniApp: App {
    // StateObject 的 autoclosure 在第一帧渲染时才求值，此时 App.init 已经跑完，
    // 所以 CrashTrap 一定先于 AppState.bootstrap 装好 —— 后面无论哪一步崩，
    // 都能在 Documents/crash.log 里留下现场。
    @StateObject private var app = AppState()
    @State private var openError: String?

    init() {
        CrashTrap.install()
        LogStore.shared.append("App.init", level: .info, tag: "boot")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                // 「文件」App 里长按 .gnoixplugin → 共享 → GnoixMini，走这条路。
                // 它比 fileImporter 可靠：不受 allowedContentTypes 的 UTType 过滤影响。
                .onOpenURL { url in
                    Task { @MainActor in receive(url) }
                }
                .alert("打开失败", isPresented: Binding(
                    get: { openError != nil },
                    set: { if !$0 { openError = nil } }
                )) {
                    Button("好") { openError = nil }
                } message: {
                    Text(openError ?? "")
                }
        }
    }

    @MainActor
    private func receive(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        do {
            if url.pathExtension.lowercased() == "json" {
                let data = try Data(contentsOf: url)
                _ = try SourceStore.shared.importData(data, sourceURL: url.lastPathComponent)
                LogStore.shared.append(
                    "从「文件」导入源：\(url.lastPathComponent)", level: .info, tag: "source"
                )
            } else {
                _ = try PluginStore.shared.install(from: url)
                LogStore.shared.append(
                    "从「文件」导入插件：\(url.lastPathComponent)", level: .info, tag: "plugin"
                )
                app.reloadPlugins()
            }
        } catch {
            openError = error.localizedDescription
            LogStore.shared.append(
                "从「文件」导入失败 \(url.lastPathComponent)：\(error.localizedDescription)",
                level: .error, tag: "host"
            )
        }
    }
}
