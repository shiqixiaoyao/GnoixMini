//
//  SourceStore.swift
//  GnoixMini
//
//  Gnoix 的「源」有两种，格式完全不同，别混：
//
//  A. 内容源订阅（视频源）—— 开发文档里的 config.json
//     { "name": "...", "version": "1.0",
//       "sites": [ { "name": "...", "type": "js"|"api", "api": "...", "searchable": 1 } ] }
//     type=api → MacCMS 采集站：{base}?ac=list / ?ac=videolist&t=&pg= / ?ac=detail&ids=
//     type=js  → 一份 .js，跑在 JavaScriptCore 里，导出 spider / rule
//
//  B. 应用源（IPA 商店源）—— source.json，AltStore/SideStore 格式
//     { "name": "...", "identifier": "...", "apps": [ { "bundleIdentifier": "...", "versions": [...] } ] }
//
//  两种都靠 JSON 顶层键自动识别（sites / apps），跟官方源的做法一致。
//

import Foundation
import Combine

// MARK: - 内容源

struct SourceSite: Identifiable, Codable, Equatable {
    var id: String { "\(type)::\(api)" }
    var name: String
    var type: String        // "js" / "api"
    var api: String
    var searchable: Int?

    var typeLabel: String { type == "js" ? "JS 爬虫" : (type == "api" ? "CMS 采集" : type) }
}

struct ContentSubscription: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var version: String?
    var sourceURL: String?      // 从 URL 导入时记录；本地文件导入为 nil
    var importedAt = Date()
    var sites: [SourceSite]

    var jsCount: Int { sites.filter { $0.type == "js" }.count }
    var apiCount: Int { sites.filter { $0.type == "api" }.count }
}

// MARK: - 应用源

struct AppSourceApp: Identifiable, Decodable {
    var id: String { bundleIdentifier }
    let name: String
    let bundleIdentifier: String
    let subtitle: String?
    let version: String?
    let downloadURL: String?

    enum CodingKeys: String, CodingKey {
        case name, bundleIdentifier, subtitle, versions
    }
    private struct Version: Decodable {
        let version: String
        let downloadURL: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        bundleIdentifier = (try? c.decode(String.self, forKey: .bundleIdentifier)) ?? ""
        subtitle = try? c.decodeIfPresent(String.self, forKey: .subtitle)
        let versions = (try? c.decodeIfPresent([Version].self, forKey: .versions)) ?? nil
        version = versions?.first?.version
        downloadURL = versions?.first?.downloadURL
    }
}

struct AppSource: Identifiable, Decodable {
    var id: String { identifier ?? name ?? UUID().uuidString }
    let name: String?
    let identifier: String?
    let subtitle: String?
    let apps: [AppSourceApp]?
}

// MARK: - 解析结果

enum SourceKind {
    case content(ContentSubscription)
    case apps(AppSource)
    case unknown
}

enum SourceParseError: LocalizedError {
    case badJSON(String)
    case noRecognizedKey

    var errorDescription: String? {
        switch self {
        case .badJSON(let s): return "JSON 解析失败：\(s)"
        case .noRecognizedKey: return "顶层既没有 sites（内容源）也没有 apps（应用源），无法识别格式"
        }
    }
}

// MARK: - Store

/// 不加 @MainActor：这里没有任何主线程专属调用（只碰 UserDefaults / LogStore / URLSession），
/// 保持 nonisolated 才能让视图的属性初始化器安全地拿到 shared。
final class SourceStore: ObservableObject {
    static let shared = SourceStore()

    @Published private(set) var subscriptions: [ContentSubscription] = []
    @Published private(set) var appSources: [AppSource] = []
    @Published var lastError: String?
    @Published var isFetching = false

    private let defaults = UserDefaults.standard
    private let subsKey = "gnoixmini.subscriptions"
    private let appsRawKey = "gnoixmini.appsources.raw"

    /// 应用源只做展示，没必要为存盘去实现 Encodable：
    /// 直接把原始 JSON 按 identifier 存下来，读的时候再解一遍。
    private var appSourceRawByID: [String: Data] = [:]

    private init() { load() }

    // MARK: 持久化

    private func load() {
        if let data = defaults.data(forKey: subsKey),
           let decoded = try? JSONDecoder().decode([ContentSubscription].self, from: data) {
            subscriptions = decoded
        }
        if let raws = defaults.dictionary(forKey: appsRawKey) as? [String: Data] {
            appSourceRawByID = raws
            appSources = raws.values.compactMap {
                try? JSONDecoder().decode(AppSource.self, from: $0)
            }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(subscriptions) {
            defaults.set(data, forKey: subsKey)
        }
        defaults.set(appSourceRawByID, forKey: appsRawKey)
    }

    // MARK: 解析

    static func parse(_ data: Data, sourceURL: String?) throws -> SourceKind {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceParseError.badJSON("顶层不是对象")
        }

        if root["sites"] != nil {
            do {
                var sub = try JSONDecoder().decode(ContentSubscription.self, from: data)
                sub.sourceURL = sourceURL
                sub.importedAt = Date()
                return .content(sub)
            } catch {
                throw SourceParseError.badJSON(error.localizedDescription)
            }
        }

        if root["apps"] != nil {
            do {
                return .apps(try JSONDecoder().decode(AppSource.self, from: data))
            } catch {
                throw SourceParseError.badJSON(error.localizedDescription)
            }
        }

        throw SourceParseError.noRecognizedKey
    }

    // MARK: 导入

    func importData(_ data: Data, sourceURL: String? = nil) throws -> SourceKind {
        let kind = try Self.parse(data, sourceURL: sourceURL)
        switch kind {
        case .content(var sub):
            // 同名订阅视为更新，不重复堆积
            subscriptions.removeAll { $0.name == sub.name }
            sub.id = UUID()
            subscriptions.append(sub)
            persist()
            LogStore.shared.append(
                "导入内容源订阅「\(sub.name)」：\(sub.sites.count) 个源（JS \(sub.jsCount) / CMS \(sub.apiCount)）",
                level: .info, tag: "source"
            )
        case .apps(let src):
            appSources.removeAll { $0.identifier == src.identifier }
            appSources.append(src)
            appSourceRawByID[src.id] = data
            persist()
            LogStore.shared.append(
                "导入应用源「\(src.name ?? src.identifier ?? "?")」：\(src.apps?.count ?? 0) 个 App",
                level: .info, tag: "source"
            )
        case .unknown:
            throw SourceParseError.noRecognizedKey
        }
        return kind
    }

    func importFromURL(_ urlString: String) async throws -> SourceKind {
        guard let url = URL(string: urlString), url.scheme != nil else {
            throw SourceParseError.badJSON("不是合法 URL")
        }
        isFetching = true
        defer { isFetching = false }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("GnoixMini/1.0", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SourceParseError.badJSON("HTTP \(http.statusCode)")
        }
        return try importData(data, sourceURL: urlString)
    }

    func removeSubscription(_ sub: ContentSubscription) {
        subscriptions.removeAll { $0.id == sub.id }
        persist()
    }

    func removeAppSource(_ src: AppSource) {
        appSources.removeAll { $0.id == src.id }
        appSourceRawByID.removeValue(forKey: src.id)
        persist()
    }

    func clearAll() {
        subscriptions.removeAll()
        appSources.removeAll()
        appSourceRawByID.removeAll()
        persist()
    }

    // MARK: 连通性测试

    /// CMS 源按 MacCMS 协议探一次分类列表；JS 源只做一次 GET 看能不能拿到脚本文本。
    static func probe(_ site: SourceSite) async -> String {
        var raw = site.api
        if site.type == "api" {
            let sep = raw.contains("?") ? "&" : "?"
            raw += "\(sep)ac=list"
        }
        guard let url = URL(string: raw) else { return "URL 非法" }

        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("GnoixMini/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            if site.type == "api" {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let classes = (obj["class"] as? [[String: Any]])?.count ?? 0
                    return "HTTP \(code) · JSON · 分类 \(classes) 个"
                }
                return "HTTP \(code) · 返回不是 JSON（\(data.count) 字节）"
            } else {
                let text = String(decoding: data.prefix(200), as: UTF8.self)
                return "HTTP \(code) · \(data.count) 字节 · \(text.prefix(40))"
            }
        } catch {
            return "请求失败：\(error.localizedDescription)"
        }
    }
}
