//
//  SourcesView.swift
//  GnoixMini
//
//  源管理。两种格式都从这里进：
//    config.json  → sites[] → 视频源（JS 爬虫 / CMS 采集）
//    source.json  → apps[]  → 应用源（IPA 商店源）
//  顶层键自动识别，跟官方源一个路子。
//

import SwiftUI
import UniformTypeIdentifiers

struct SourcesView: View {
    @ObservedObject private var store = SourceStore.shared

    @State private var urlText = ""
    @State private var showImporter = false
    @State private var errorText: String?
    @State private var probeResults: [String: String] = [:]

    var body: some View {
        NavigationStack {
            List {
                importSection
                contentSection
                appSourceSection
            }
            .navigationTitle("源")
            .fileImporter(
                isPresented: $showImporter,
                // 同插件页：自定义扩展名在系统里没有 UTType 时会被静默过滤，
                // 直接放行所有文件，格式校验交给 importData。
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                handleFileImport(result)
            }
            .alert("导入失败", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("好") { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
        }
    }

    // MARK: 导入

    private var importSection: some View {
        Section {
            HStack {
                TextField("源地址（https://.../config.json）", text: $urlText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote)

                Button {
                    Task { await importURL() }
                } label: {
                    if store.isFetching {
                        ProgressView()
                    } else {
                        Text("导入").bold()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(urlText.isEmpty || store.isFetching)
            }

            Button {
                showImporter = true
            } label: {
                Label("从本地 JSON 文件导入", systemImage: "doc.badge.plus")
            }

            if !store.subscriptions.isEmpty || !store.appSources.isEmpty {
                Button(role: .destructive) {
                    store.clearAll()
                    probeResults.removeAll()
                } label: {
                    Label("清空全部源", systemImage: "trash")
                }
            }
        } header: {
            Text("添加源")
        } footer: {
            Text("内容源订阅要求顶层有 sites；应用源要求顶层有 apps。格式不对会直接报错，不会静默吞掉。")
        }
    }

    // MARK: 内容源

    @ViewBuilder
    private var contentSection: some View {
        if store.subscriptions.isEmpty {
            Section("内容源订阅") {
                Text("还没有订阅。导入一份 config.json 试试。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(store.subscriptions) { sub in
                Section {
                    ForEach(sub.sites) { site in
                        siteRow(site)
                    }
                } header: {
                    HStack {
                        Text(sub.name)
                        Spacer()
                        Text("\(sub.sites.count) 源")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let u = sub.sourceURL {
                            Text(u).font(.caption2.monospaced()).lineLimit(1)
                        }
                        Text("JS 爬虫 \(sub.jsCount) · CMS 采集 \(sub.apiCount)")
                    }
                }
            }
        }
    }

    private func siteRow(_ site: SourceSite) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(site.name).font(.subheadline)
                Spacer()
                Text(site.typeLabel)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(typeColor(site).opacity(0.15), in: Capsule())
                    .foregroundStyle(typeColor(site))
            }
            Text(site.api)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            HStack {
                if let r = probeResults[site.id] {
                    Text(r)
                        .font(.caption2)
                        .foregroundStyle(r.hasPrefix("HTTP 2") ? .green : .orange)
                } else {
                    Button("测连通") {
                        Task {
                            probeResults[site.id] = "探测中…"
                            probeResults[site.id] = await SourceStore.probe(site)
                        }
                    }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func typeColor(_ site: SourceSite) -> Color {
        site.type == "js" ? .purple : .blue
    }

    // MARK: 应用源

    @ViewBuilder
    private var appSourceSection: some View {
        if !store.appSources.isEmpty {
            ForEach(store.appSources) { src in
                Section {
                    ForEach(src.apps ?? []) { app in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name.isEmpty ? app.bundleIdentifier : app.name)
                                .font(.subheadline)
                            Text(app.bundleIdentifier)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            if let v = app.version {
                                Text("最新 \(v)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("应用源 · \(src.name ?? src.identifier ?? "未命名")")
                }
            }
        }
    }

    // MARK: 动作

    private func importURL() async {
        do {
            _ = try await store.importFromURL(urlText.trimmingCharacters(in: .whitespacesAndNewlines))
            urlText = ""
        } catch {
            errorText = error.localizedDescription
            LogStore.shared.append("源导入失败：\(error.localizedDescription)", level: .error, tag: "source")
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: url)
            _ = try store.importData(data, sourceURL: url.lastPathComponent)
        } catch {
            errorText = error.localizedDescription
        }
    }
}
