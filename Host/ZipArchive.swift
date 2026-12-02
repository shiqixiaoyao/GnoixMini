//
//  ZipArchive.swift
//  GnoixMini
//
//  .gnoixplugin 本质就是一个 ZIP（PK\x03\x04），里面是
//      manifest.json
//      <Name>.framework/<Name>
//      <Name>.framework/Frameworks/...（私有依赖）
//
//  这里只实现「读 + 解包到目录」这一半，够用且没有第三方依赖。
//  deflate 用 Apple 的 Compression 框架（COMPRESSION_ZLIB 接的是裸 DEFLATE 流，
//  正好对上 ZIP 的 method 8，不需要 zlib 头）。
//

import Foundation
import Compression

enum ZipError: LocalizedError {
    case notZip
    case corrupt(String)
    case unsupportedMethod(UInt16)
    case inflateFailed(String)

    var errorDescription: String? {
        switch self {
        case .notZip: return "不是合法的 ZIP（缺少 PK 头）"
        case .corrupt(let s): return "ZIP 结构损坏：\(s)"
        case .unsupportedMethod(let m): return "不支持的压缩方式：\(m)（只支持 store/deflate）"
        case .inflateFailed(let n): return "解压失败：\(n)"
        }
    }
}

struct ZipEntry {
    let path: String
    let method: UInt16
    let compressedSize: Int
    let uncompressedSize: Int
    let localHeaderOffset: Int
    let isDirectory: Bool
}

struct ZipArchive {
    private let data: [UInt8]

    init(data: Data) throws {
        guard data.count > 22 else { throw ZipError.notZip }
        self.data = [UInt8](data)
        guard data.count >= 4, data[0] == 0x50, data[1] == 0x4B else { throw ZipError.notZip }
    }

    // MARK: - 小端读取

    private func u16(_ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func u32(_ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    // MARK: - 中央目录

    /// 从尾部往前找 EOCD（0x06054b50）。注释最长 65535，所以最多回扫这么多。
    private func endOfCentralDirectory() throws -> Int {
        let maxBack = min(data.count, 66_000)
        var i = data.count - 22
        let lowerBound = data.count - maxBack
        while i >= lowerBound {
            if data[i] == 0x50, data[i + 1] == 0x4B, data[i + 2] == 0x05, data[i + 3] == 0x06 {
                return i
            }
            i -= 1
        }
        throw ZipError.corrupt("找不到 EOCD")
    }

    func entries() throws -> [ZipEntry] {
        let eocd = try endOfCentralDirectory()
        let count = Int(u16(eocd + 10))
        let cdOffset = Int(u32(eocd + 16))

        var result: [ZipEntry] = []
        var p = cdOffset
        for _ in 0..<count {
            guard p + 46 <= data.count else { throw ZipError.corrupt("中央目录越界") }
            guard u32(p) == 0x02014b50 else { throw ZipError.corrupt("中央目录签名不符") }

            let method = u16(p + 10)
            let compressed = Int(u32(p + 20))
            let uncompressed = Int(u32(p + 24))
            let nameLen = Int(u16(p + 28))
            let extraLen = Int(u16(p + 30))
            let commentLen = Int(u16(p + 32))
            let localOffset = Int(u32(p + 42))

            let nameStart = p + 46
            guard nameStart + nameLen <= data.count else { throw ZipError.corrupt("文件名越界") }
            let nameBytes = Array(data[nameStart..<(nameStart + nameLen)])
            let name = String(decoding: nameBytes, as: UTF8.self)

            result.append(ZipEntry(
                path: name,
                method: method,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localOffset,
                isDirectory: name.hasSuffix("/")
            ))

            p = nameStart + nameLen + extraLen + commentLen
        }
        return result
    }

    // MARK: - 取单个文件的原始字节

    private func rawBytes(of entry: ZipEntry) throws -> Data {
        let lh = entry.localHeaderOffset
        guard lh + 30 <= data.count else { throw ZipError.corrupt("本地头越界") }
        guard u32(lh) == 0x04034b50 else { throw ZipError.corrupt("本地头签名不符") }
        let nameLen = Int(u16(lh + 26))
        let extraLen = Int(u16(lh + 28))
        let start = lh + 30 + nameLen + extraLen
        let end = start + entry.compressedSize
        guard end <= data.count else { throw ZipError.corrupt("数据区越界") }
        return Data(data[start..<end])
    }

    func read(_ entry: ZipEntry) throws -> Data {
        let raw = try rawBytes(of: entry)
        switch entry.method {
        case 0:
            return raw
        case 8:
            return try inflate(raw, expectedSize: entry.uncompressedSize, name: entry.path)
        default:
            throw ZipError.unsupportedMethod(entry.method)
        }
    }

    private func inflate(_ input: Data, expectedSize: Int, name: String) throws -> Data {
        guard !input.isEmpty else { return Data() }
        // 空文件、或解压后为 0 字节
        if expectedSize == 0 { return Data() }

        let dstCapacity = expectedSize
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dst.deallocate() }

        let written = input.withUnsafeBytes { (srcRaw: UnsafeRawBufferPointer) -> Int in
            guard let src = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
            return compression_decode_buffer(
                dst, dstCapacity,
                src, input.count,
                nil, COMPRESSION_ZLIB
            )
        }

        guard written > 0 else { throw ZipError.inflateFailed(name) }
        return Data(bytes: dst, count: written)
    }

    // MARK: - 解包到目录

    /// 解压全部条目到 destination。做了 zip-slip 防护（拒绝 .. 跳出目标目录）。
    @discardableResult
    func extractAll(to destination: URL, fileManager fm: FileManager = .default) throws -> [String] {
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var written: [String] = []

        let base = destination.standardizedFileURL.path
        for entry in try entries() {
            // 归一化并校验路径
            let target = destination.appendingPathComponent(entry.path).standardizedFileURL
            guard target.path == base || target.path.hasPrefix(base + "/") else {
                throw ZipError.corrupt("非法路径（尝试越出目标目录）：\(entry.path)")
            }

            if entry.isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }

            try fm.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let payload = try read(entry)
            try payload.write(to: target, options: .atomic)
            written.append(entry.path)

            // 保住可执行位：framework 里的二进制必须可执行，否则 dlopen 直接 EACCES
            if !entry.path.hasSuffix(".json") && !entry.path.hasSuffix(".plist") {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            }
        }
        return written
    }
}
