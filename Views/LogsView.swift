//
//  LogsView.swift
//  GnoixMini
//
//  契约层的 GnoixLogging 落点。插件打的所有日志都会出现在这里，
//  真机排查时不用连电脑。
//

import SwiftUI
import UIKit
import GnoixPluginKit

struct LogsView: View {
    @ObservedObject private var store = LogStore.shared

    @State private var minLevel: GnoixLogLevel = .info
    @State private var showShare = false

    private var filtered: [LogEntry] {
        store.entries.filter { $0.level.rawValue >= minLevel.rawValue }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        CrashLogView()
                    } label: {
                        Label("崩溃现场（Documents/crash.log）", systemImage: "waveform.path.ecg")
                    }
                } footer: {
                    Text("未捕获异常与 SIGSEGV/ABRT/BUS/ILL 会写在这里。SIGKILL（签名校验失败、看门狗、内存超限）抓不到，那种情况只能靠插件页的加载时间线判断。")
                }

                Section {
                    Picker("级别", selection: $minLevel) {
                        Text("全部").tag(GnoixLogLevel.info)
                        Text("警告以上").tag(GnoixLogLevel.warn)
                        Text("仅错误").tag(GnoixLogLevel.error)
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    if filtered.isEmpty {
                        Text("暂无日志").foregroundStyle(.secondary)
                    }
                    ForEach(filtered.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.levelText)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(color(entry.level))
                                Text(entry.tag)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(entry.date, style: .time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(entry.message)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                    }
                } header: {
                    Text("\(filtered.count) 条")
                }
            }
            .navigationTitle("日志")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showShare = true
                        } label: {
                            Label("导出全部日志", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) {
                            store.clear()
                        } label: {
                            Label("清空", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(text: store.export())
            }
        }
    }

    private func color(_ level: GnoixLogLevel) -> Color {
        switch level {
        case .info: return .secondary
        case .warn: return .orange
        case .error: return .red
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - 崩溃现场

/// 直读 Documents/crash.log。
/// 真机闪退后重新打开 App，这里就是唯一能看到死因的地方。
struct CrashLogView: View {
    @State private var text: String = ""
    @State private var showShare = false

    var body: some View {
        ScrollView {
            Text(text.isEmpty ? "还没有崩溃记录。\n\n这通常意味着：进程是被 SIGKILL 带走的（签名校验失败 / 看门狗 / 内存超限），那种死法不给任何写文件的机会。" : text)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .navigationTitle("崩溃现场")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        text = CrashTrap.contents()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    Button {
                        showShare = true
                    } label: {
                        Label("导出", systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) {
                        CrashTrap.clear()
                        text = ""
                    } label: {
                        Label("清空", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showShare) {
            ShareSheet(text: text)
        }
        .onAppear { text = CrashTrap.contents() }
    }
}
