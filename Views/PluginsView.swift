//
//  PluginsView.swift
//  GnoixMini
//
//  插件管理器。这里不做「一键变魔术」，而是把每个插件卡在哪一步摊开给你看：
//  清单 → 版本 → 二进制 → 依赖 → dlopen → 入口类，六段全绿才是真的加载成功。
//

import SwiftUI
import UniformTypeIdentifiers
import GnoixPluginKit

struct PluginsView: View {
    @ObservedObject private var store = PluginStore.shared
    @EnvironmentObject private var app: AppState

    @State private var showImporter = false
    @State private var importError: String?
    @State private var pendingDelete: PluginRecord?

    /// 这里必须用 `public.item`（任意文件/文件夹）。
    ///
    /// 之前写的是 `[.zip, .data]`：`.gnoixplugin` 是自定义扩展名，系统里没有
    /// 注册对应 UTType，`UTType(filenameExtension:)` 拿到的是没有继承关系的
    /// 动态类型，文件选择器会把真实包置灰——表现就是「在文件里选不了」。
    /// 放成 `.item` 后所有东西都能选，类型校验交给 install(from:) 自己做，
    /// 错误信息也比系统过滤器的沉默拒绝有用得多。
    private let pluginUTType: [UTType] = [.item]

    var body: some View {
        NavigationStack {
            List {
                summarySection

                Section {
                    if store.plugins.isEmpty {
                        Text("没有发现任何插件包")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.plugins) { record in
                        NavigationLink {
                            PluginDetailView(record: record)
                        } label: {
                            PluginRow(record: record)
                        }
                        .swipeActions(edge: .trailing) {
                            if record.origin == .installed {
                                Button(role: .destructive) {
                                    pendingDelete = record
                                } label: {
                                    Label("卸载", systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    Text("已发现插件")
                } footer: {
                    Text("只有跟着本 App 一起编译签名的插件（Info.plist 里 GnoixPluginAutoLoad=true）才会在启动时自动 dlopen。第三方二进制默认不碰——签名主体对不上时，iOS 是在 dlopen 内部直接 SIGKILL，App 没有任何机会捕获，只能靠「不加载」来保命。")
                }

                Section {
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入 .gnoixplugin", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        app.reloadPlugins()
                    } label: {
                        Label("重新扫描并加载", systemImage: "arrow.clockwise")
                    }
                } footer: {
                    Text("两种方式：① 点上面按钮，选择器里允许选「所有文件」；② 在「文件」App 里长按 .gnoixplugin → 共享 → GnoixMini。也可以直接把包放进 我的 iPhone → GnoixMini → Plugins/ 再点「重新扫描并加载」。")
                }
            }
            .navigationTitle("插件")
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: pluginUTType,
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
            .alert("导入失败", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("好") { importError = nil }
            } message: {
                Text(importError ?? "")
            }
            .confirmationDialog(
                "卸载 \(pendingDelete?.name ?? "")？",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除插件目录", role: .destructive) {
                    if let r = pendingDelete {
                        try? store.uninstall(r)
                        app.reloadPlugins()
                    }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            }
        }
    }

    // MARK: 概览

    private var loadedCount: Int {
        store.plugins.reduce(0) { $0 + ($1.state.isLoaded ? 1 : 0) }
    }

    private var failedCount: Int {
        store.plugins.reduce(0) { partial, record in
            if case .failed = record.state { return partial + 1 }
            return partial
        }
    }

    private var summarySection: some View {
        Section {
            HStack {
                StatBadge(title: "已加载", value: "\(loadedCount)", tint: .green)
                Divider()
                StatBadge(title: "失败", value: "\(failedCount)", tint: .red)
                Divider()
                StatBadge(title: "模块", value: "\(app.moduleIDs.count)", tint: .accentColor)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: 导入

    private func handleImport(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let record = try store.install(from: url)
            LogStore.shared.append("导入成功：\(record.name)（\(record.id)）", level: .info, tag: "plugin")
            app.reloadPlugins()
        } catch {
            importError = error.localizedDescription
            LogStore.shared.append("导入失败：\(error.localizedDescription)", level: .error, tag: "plugin")
        }
    }
}

// MARK: - 行

struct PluginRow: View {
    @ObservedObject var record: PluginRecord

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: record.quarantined ? "exclamationmark.shield.fill" : record.state.symbol)
                .foregroundStyle(tint)
                .font(.title3)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.name).font(.headline)
                    Text("v\(record.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if record.quarantined {
                        Text("隔离")
                            .font(.caption2.bold())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text("\(record.origin.rawValue) · \(record.id)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if case .failed(let reason) = record.state {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var tint: Color {
        switch record.state {
        case .loaded: return .green
        case .failed: return .red
        case .skipped: return .orange
        case .pending: return .secondary
        }
    }
}

struct StatBadge: View {
    let title: String
    let value: String
    let tint: Color

    var body: some View {
        VStack(spacing: 2) {
            Text(value).font(.title3.monospacedDigit()).foregroundStyle(tint)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 详情

struct PluginDetailView: View {
    @ObservedObject var record: PluginRecord

    var body: some View {
        List {
            Section("清单") {
                LabeledContent("id", value: record.id)
                LabeledContent("名称", value: record.name)
                LabeledContent("版本", value: record.version)
                LabeledContent("apiVersion", value: "\(record.apiVersion)")
                LabeledContent("entryClass", value: record.entryClass)
                LabeledContent("来源", value: record.origin.rawValue)
                if let a = record.author { LabeledContent("作者", value: a) }
                if let d = record.details { Text(d).font(.footnote).foregroundStyle(.secondary) }
            }

            Section {
                if record.state.isLoaded {
                    Label("已加载，无需重复 dlopen", systemImage: "checkmark.seal")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        PluginStore.shared.loadManually(record)
                    } label: {
                        Label(record.quarantined ? "强制重试（有崩溃风险）" : "加载这个插件",
                              systemImage: "play.circle")
                    }
                }
                if record.quarantined {
                    Text("上一次加载它时进程直接死了。iOS 对签名不匹配的镜像是在 dlopen 里用 SIGKILL 处理的，App 内部一行 catch 都拦不到，所以默认隔离，只有你手动点重试才会再碰它。")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("动作")
            }

            Section("加载状态") {
                HStack {
                    Image(systemName: record.state.symbol).foregroundStyle(stateColor)
                    Text(record.state.text)
                }
                if let m = record.moduleIDRegistered {
                    LabeledContent("已注册模块", value: m)
                }
                LabeledContent("二进制已签名", value: record.binarySigned ? "是" : "否")
                if let url = record.binaryURL {
                    Text(url.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if !record.dependencies.isEmpty {
                Section {
                    ForEach(record.dependencies) { dep in
                        HStack(alignment: .top) {
                            Image(systemName: dep.isFound ? "checkmark.circle.fill" : (dep.isWeak ? "circle.dashed" : "xmark.circle.fill"))
                                .foregroundStyle(dep.isFound ? .green : (dep.isWeak ? .secondary : .red))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dep.raw).font(.caption.monospaced())
                                Text(dep.resolved?.lastPathComponent ?? "未找到")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("动态依赖（LC_LOAD_DYLIB）")
                } footer: {
                    Text("这些是 dlopen 之前就能算出来的。红色的项一定会导致加载失败。")
                }
            }

            if !record.timeline.isEmpty {
                Section("加载时间线") {
                    ForEach(Array(record.timeline.enumerated()), id: \.offset) { item in
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(item.offset + 1)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 16, alignment: .trailing)
                            Text(item.element)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .navigationTitle(record.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var stateColor: Color {
        switch record.state {
        case .loaded: return .green
        case .failed: return .red
        case .skipped: return .orange
        case .pending: return .secondary
        }
    }
}
