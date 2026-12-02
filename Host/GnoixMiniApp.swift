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

    init() {
        CrashTrap.install()
        LogStore.shared.append("App.init", level: .info, tag: "boot")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
        }
    }
}
