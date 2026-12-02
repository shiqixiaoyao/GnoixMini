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

    private var pluginUTType: [UTType] {
        var types: [UTType] = []
        if let t = UTType(filenameExtension: "gnoixplugin") { types.append(t) }
        types.append(.zip)
        types.append(.data)
        return types
    }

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
                    Text("「宿主内嵌」的插件跟 App 一起签名，能真正 dlopen；「沙盒安装」的插件二进制未签名，iOS 会拒绝加载——这正是官方需要内置 ZSign 递归重签的原因。")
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
                    Text("也可以直接把包丢进「文件」App 的 我的 iPhone → GnoixMini → Plugins/。")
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
            Image(systemName: record.state.symbol)
                .foregroundStyle(tint)
                .font(.title3)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(record.name).font(.headline)
                    Text("v\(record.version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
