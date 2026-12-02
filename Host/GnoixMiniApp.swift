//
//  GnoixMiniApp.swift
//  GnoixMini
//

import SwiftUI
import GnoixPluginKit

@main
struct GnoixMiniApp: App {
    @StateObject private var app = AppState()

    init() {
        // 插件 register() 必须在 UI 构建前跑完，所以放在 App.init 阶段
        LogStore.shared.append("App.init", level: .info, tag: "boot")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .task {
                    // task 在主 actor 上执行且只跑一次
                    app.bootstrap()
                }
        }
    }
}
