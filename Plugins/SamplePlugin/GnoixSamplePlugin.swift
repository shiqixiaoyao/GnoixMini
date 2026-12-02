//
//  GnoixSamplePlugin.swift
//  GnoixSamplePlugin
//
//  一个「真的从 .framework 里被 dlopen 出来」的插件。
//
//  它存在的唯一目的：让宿主的七步加载链有一份可跑通的对照物。
//
//     1. 找包        Bundle/Frameworks/GnoixSamplePlugin.framework
//     2. 读清单      Info.plist 里的 GnoixPluginID / EntryClass / APIVersion
//     3. 校验版本    apiVersion == 1
//     4. 定位二进制  GnoixSamplePlugin.framework/GnoixSamplePlugin
//     5. 依赖预检    LC_LOAD_DYLIB → @rpath/GnoixPluginKit.framework/GnoixPluginKit
//     6. dlopen      RTLD_NOW
//     7. 入口类回调  NSClassFromString("GnoixSamplePlugin") → +register()
//
//  官方插件（VideoPlugin / MusicPlugin）走的是同一条路，差别只在它们
//  还额外依赖 Kingfisher、SnapKit 这类私有 framework。
//
//  ── 为什么必须是 @objc 类而不是纯 Swift 类 ──
//  Swift 没有稳定 ABI。宿主和插件是两次独立编译的产物，按 Swift 符号
//  查找类极容易因为编译器版本差异失败。Objective-C 运行时的类名查找是
//  稳定的，这也是上游把入口协议标成 @objc(GnoixPluginEntryPoint) 的原因。
//

import Foundation
import SwiftUI
import GnoixPluginKit

// MARK: - 入口

/// 类名必须与 Info.plist 的 `GnoixPluginEntryClass` 完全一致（这里是 ObjC 名）。
@objc(GnoixSamplePlugin)
public final class GnoixSamplePlugin: NSObject, GnoixPluginEntryPoint {

    /// 宿主通过 `class_getClassMethod` 找到 `+register` 并直接调用 IMP。
    /// 这里只做一件事：把模块登记进共享的 ModuleRegistry。
    ///
    /// 注意 `ModuleRegistry.shared` 能跨二进制共享，靠的是 GnoixPluginKit 是
    /// 动态 framework —— 宿主和插件链接到同一个 @rpath 路径，运行时是同一份
    /// 单例。如果把它静态链进宿主，插件里的 `ModuleRegistry.shared` 会是另一
    /// 个实例，注册完宿主什么也看不到。
    public static func register() {
        ModuleRegistry.shared.register(
            RegisteredModule(
                descriptor: SampleModule.descriptor,
                capabilities: SampleModule.capabilities,
                makeModule: { SampleModule() }
            )
        )
    }
}

// MARK: - 模块

public final class SampleModule: GnoixModule {

    /// `nonisolated` 是必要的：注册表把工厂包在 `() -> GnoixModule` 这个
    /// **非隔离**闭包里，而 GnoixModule 是 @MainActor 协议，类整体会被推断
    /// 成 @MainActor 隔离。构造本身不碰 UI，所以显式放开隔离是安全的；
    /// 真正需要主线程的是 makeRootView。
    public nonisolated init() {}

    public static var descriptor: GnoixModuleDescriptor {
        GnoixModuleDescriptor(
            id: "sample",
            title: "示例插件",
            iconSystemName: "shippingbox.fill",
            order: 10,
            version: "1.0.0"
        )
    }

    /// 声明需要的能力。宿主据此决定授予 / 降级 / 拒绝。
    /// 这里只声明本地网络，用来演示能力协商。
    public static var capabilities: Set<GnoixCapability> { [.localNetwork] }

    public func makeRootView(context: GnoixModuleContext) -> AnyView {
        AnyView(SampleModuleView(context: context))
    }

    public func moduleDidActivate() {}
    public func moduleDidDeactivate() {}
}

// MARK: - 视图

/// 这整个 Tab 的内容都由插件自己渲染，宿主只负责给它一个位置。
/// 页面上的每个值都来自宿主注入的 GnoixModuleContext —— 插件没有 import
/// UIKit 之外任何宿主内部类型，也拿不到 UserDefaults、FileManager 的全局入口。
struct SampleModuleView: View {
    let context: GnoixModuleContext

    @State private var beatCount: Int = 0
    @State private var lastWrite: String = "—"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("这个 Tab 是插件造出来的")
                            .font(.headline)
                        Text("GnoixSamplePlugin.framework 在启动时被 dlopen，"
                             + "入口类的 +register() 把 SampleModule 登记进 ModuleRegistry，"
                             + "装配层读到注册表后自动长出这个 Tab。宿主 Core 里没有任何一行 import 它。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                Section("宿主注入的上下文") {
                    KeyValueRow(key: "moduleID", value: context.moduleID)
                    KeyValueRow(key: "数据目录", value: relative(context.storage.dataDirectory.path))
                    KeyValueRow(key: "缓存目录", value: relative(context.storage.cacheDirectory.path))
                    KeyValueRow(key: "占用", value: byteText(context.storage.currentUsageBytes()))
                    KeyValueRow(key: "网络", value: context.network.isConnected
                                ? (context.network.isWiFi ? "WiFi" : "蜂窝") : "离线")
                    KeyValueRow(key: "外观", value: context.theme.isDarkMode ? "深色" : "浅色")
                    KeyValueRow(key: "圆角", value: "\(Int(context.theme.cardCornerRadius)) pt")
                }

                Section {
                    Button {
                        beatCount += 1
                        let url = context.storage.dataDirectory
                            .appendingPathComponent("heartbeat.txt")
                        let body = "beat=\(beatCount) at=\(ISO8601DateFormatter().string(from: Date()))\n"
                        do {
                            try body.write(to: url, atomically: true, encoding: .utf8)
                            lastWrite = "第 \(beatCount) 次写入成功"
                            context.logger.log("写入 heartbeat #\(beatCount)", level: .info, tag: "sample")
                        } catch {
                            lastWrite = "写入失败：\(error.localizedDescription)"
                            context.logger.log("写入失败 \(error)", level: .error, tag: "sample")
                        }
                    } label: {
                        Label("写一条 heartbeat 到模块沙盒", systemImage: "heart.text.square")
                    }

                    Button {
                        context.logger.log("来自插件的手动日志", level: .warn, tag: "sample")
                        lastWrite = "已向宿主日志页投递一条 WARN"
                    } label: {
                        Label("向宿主日志投递一条记录", systemImage: "text.append")
                    }

                    KeyValueRow(key: "上次结果", value: lastWrite)
                } header: {
                    Text("副作用必须经过 context")
                } footer: {
                    Text("插件不允许自己摸 UserDefaults / FileManager 全局入口，所有落盘都走 context.storage，所有日志都走 context.logger。这样宿主换实现时插件不用改。")
                }

                Section("能力声明") {
                    ForEach(Array(SampleModule.capabilities).sorted { $0.rawValue < $1.rawValue }, id: \.self) { cap in
                        Label(cap.rawValue, systemImage: "checkmark.seal")
                            .font(.footnote)
                    }
                    if SampleModule.capabilities.isEmpty {
                        Text("未声明任何额外能力").foregroundStyle(.secondary)
                    }
                }

                Section("契约版本") {
                    // 插件侧只能声明自己按哪个版本编译；真正裁决的是宿主
                    // （PluginLoader.PluginAPI.version），不一致就直接拒绝加载。
                    KeyValueRow(key: "apiVersion", value: "1")
                    KeyValueRow(key: "模块版本", value: SampleModule.descriptor.version)
                    KeyValueRow(key: "排序权重", value: "\(SampleModule.descriptor.order)")
                    KeyValueRow(key: "图标", value: SampleModule.descriptor.iconSystemName)
                }
            }
            .navigationTitle(SampleModule.descriptor.title)
        }
    }

    private func relative(_ path: String) -> String {
        if let r = path.range(of: "/Documents/") {
            return "Documents/" + path[r.upperBound...]
        }
        return path
    }

    private func byteText(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }
}

private struct KeyValueRow: View {
    let key: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
