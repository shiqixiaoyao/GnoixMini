//
//  RootView.swift
//  GnoixMini
//
//  装配层：Tab 不是写死的，是从 ModuleRegistry 里长出来的。
//  插件注册了 video，就自动多一个「视频」Tab —— 这正是「微内核」的含义：
//  Core 里没有任何一处 import 具体模块。
//

import SwiftUI
import GnoixPluginKit

struct RootView: View {
    @EnvironmentObject private var app: AppState
    @State private var selection: String = TabID.plugins

    enum TabID {
        static let plugins = "__tab.plugins"
        static let sources = "__tab.sources"
        static let logs    = "__tab.logs"
    }

    @MainActor
    private var modules: [RegisteredModule] {
        ModuleRegistry.shared.sortedModules
    }

    var body: some View {
        TabView(selection: $selection) {
            // ── 插件装配出来的模块 Tab ──
            if modules.isEmpty {
                EmptyModulesView()
                    .tabItem { Label("模块", systemImage: "square.stack.3d.up.slash") }
                    .tag("__tab.empty")
            } else {
                ForEach(modules) { module in
                    ModuleTabHost(moduleID: module.id)
                        .tabItem {
                            Label(module.descriptor.title, systemImage: module.descriptor.iconSystemName)
                        }
                        .tag(module.id)
                }
            }

            PluginsView()
                .tabItem { Label("插件", systemImage: "puzzlepiece.extension") }
                .tag(TabID.plugins)

            SourcesView()
                .tabItem { Label("源", systemImage: "antenna.radiowaves.left.and.right") }
                .tag(TabID.sources)

            LogsView()
                .tabItem { Label("日志", systemImage: "text.alignleft") }
                .tag(TabID.logs)
        }
        .onAppear {
            // 有模块时默认落在第一个模块 Tab 上（跟真实产品一致）
            if !modules.isEmpty, selection == TabID.plugins {
                selection = modules[0].id
            }
        }
    }
}

// MARK: - 单个模块 Tab 的宿主

/// 负责渲染一个模块的根视图，并把 Tab 的显示/隐藏翻译成模块生命周期回调。
struct ModuleTabHost: View {
    let moduleID: String
    @EnvironmentObject private var app: AppState

    var body: some View {
        app.rootView(for: moduleID)
            .onAppear { app.activate(id: moduleID) }
            .onDisappear { app.deactivate(id: moduleID) }
    }
}

// MARK: - 空状态

struct EmptyModulesView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("没有可用的模块").font(.headline)
                        Text("注册表是空的，说明没有任何插件成功 register()。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }

                Section("下一步") {
                    NavigationLink {
                        PluginsView()
                    } label: {
                        Label("打开插件页看加载诊断", systemImage: "stethoscope")
                    }
                }

                Section("常见原因") {
                    Label("宿主内嵌插件未随包提供", systemImage: "shippingbox")
                        .font(.footnote)
                    Label("插件依赖的 framework 没找到（@rpath 解析失败）", systemImage: "link.badge.plus")
                        .font(.footnote)
                    Label("入口类名与 @objc 名不一致", systemImage: "textformat.abc")
                        .font(.footnote)
                }
            }
            .navigationTitle("模块")
        }
    }
}
