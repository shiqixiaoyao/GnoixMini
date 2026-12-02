//
//  MachOInspector.swift
//  GnoixMini
//
//  为什么宿主需要读 Mach-O：
//  插件的依赖是写在二进制里的 LC_LOAD_DYLIB，宿主在 dlopen 之前就能知道
//  「它要哪些库、这些库能不能找到、有没有签名」。这样失败时给出的是
//  可行动的结论，而不是一句 dyld 的黑话。
//
//  实测官方 VideoPlugin 的依赖情况：
//      @rpath/GnoixPluginKit.framework/GnoixPluginKit   ← 宿主必须提供
//      @rpath/SwiftSoup.framework/SwiftSoup             ← 插件包内自带
//      @rpath/Kanna.framework/Kanna                     ← 插件包内自带
//      @rpath/SnapKit.framework/SnapKit                 ← 插件包内自带
//      @rpath/Kingfisher.framework/Kingfisher           ← 插件包内【没有】，必须宿主提供
//  少了 Kingfisher，dlopen 一定失败，而报错只会说 "Library not loaded: @rpath/Kingfisher..."
//

import Foundation

struct MachODylib {
    let path: String
    let isWeak: Bool
}

struct MachOInfo {
    var is64: Bool = false
    var cpuType: UInt32 = 0
    var dylibs: [MachODylib] = []
    var rpaths: [String] = []
    var installName: String?
    var hasCodeSignature: Bool = false

    var archName: String {
        switch cpuType {
        case 0x0100_000C: return "arm64"
        case 0x0200_000C: return "arm64e"
        case 0x0000_0007: return "i386"
        case 0x0100_0007: return "x86_64"
        default: return String(format: "cpu_%08x", cpuType)
        }
    }
}

enum MachOInspector {
    private static let LC_LOAD_DYLIB: UInt32 = 0x0C
    private static let LC_ID_DYLIB: UInt32 = 0x0D
    private static let LC_LOAD_WEAK_DYLIB: UInt32 = 0x8000_001F
    private static let LC_RPATH: UInt32 = 0x8000_001C
    private static let LC_CODE_SIGNATURE: UInt32 = 0x1D
    private static let MH_MAGIC_64: UInt32 = 0xFEED_FACF
    private static let FAT_MAGIC: UInt32 = 0xCAFE_BABE

    /// 解析一个 Mach-O 文件；失败返回 nil（比如它其实是个脚本或文本）
    static func inspect(url: URL) -> MachOInfo? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return inspect(data: data)
    }

    static func inspect(data: Data) -> MachOInfo? {
        guard data.count >= 32 else { return nil }

        func u32(_ o: Int) -> UInt32 {
            guard o + 4 <= data.count else { return 0 }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }
        }

        let magic = UInt32(littleEndian: u32(0))

        // FAT 包：取第一个 arm64 切片
        if magic == FAT_MAGIC {
            let nArch = u32(4)
            guard nArch > 0, nArch < 32 else { return nil }
            // fat_arch: cputype(4) cpusubtype(4) offset(4) size(4) align(4)
            var chosen: (off: Int, size: Int)?
            for i in 0..<Int(nArch) {
                let base = 8 + i * 20
                let cputype = u32(base)
                let offset = Int(u32(base + 8))
                let size = Int(u32(base + 12))
                if chosen == nil { chosen = (offset, size) }
                if cputype == 0x0100_000C { chosen = (offset, size); break }
            }
            guard let c = chosen, c.off + c.size <= data.count else { return nil }
            let slice = data.subdata(in: c.off..<(c.off + c.size))
            return inspect(data: slice)
        }

        guard magic == MH_MAGIC_64, data.count >= 32 else { return nil }

        var info = MachOInfo()
        info.is64 = true
        info.cpuType = u32(4)
        let ncmds = Int(u32(16))

        var offset = 32
        for _ in 0..<ncmds {
            guard offset + 8 <= data.count else { break }
            let cmd = u32(offset)
            let cmdsize = Int(u32(offset + 4))
            guard cmdsize >= 8, offset + cmdsize <= data.count else { break }

            if cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB || cmd == LC_ID_DYLIB || cmd == LC_RPATH {
                let strOff = Int(u32(offset + 8))
                if strOff > 0, offset + strOff < data.count {
                    let end = min(offset + cmdsize, data.count)
                    let bytes = data[(offset + strOff)..<end]
                    let s = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                    switch cmd {
                    case LC_ID_DYLIB: info.installName = s
                    case LC_RPATH: info.rpaths.append(s)
                    case LC_LOAD_WEAK_DYLIB: info.dylibs.append(MachODylib(path: s, isWeak: true))
                    default: info.dylibs.append(MachODylib(path: s, isWeak: false))
                    }
                }
            } else if cmd == LC_CODE_SIGNATURE {
                info.hasCodeSignature = true
            }

            offset += cmdsize
        }
        return info
    }

    /// 把 @rpath/xxx 解析成真实路径。searchRoots 是可能的 Frameworks 目录。
    static func resolve(_ dylibPath: String, searchRoots: [URL], rpaths: [String]) -> URL? {
        let fm = FileManager.default

        func expand(_ p: String) -> String {
            p.replacingOccurrences(of: "@executable_path", with: Bundle.main.bundlePath)
        }

        // 绝对路径直接查
        if dylibPath.hasPrefix("/") {
            return fm.fileExists(atPath: dylibPath) ? URL(fileURLWithPath: dylibPath) : nil
        }

        guard dylibPath.hasPrefix("@rpath/") else {
            // @loader_path / @executable_path 之类，做一次粗暴替换
            let p = expand(dylibPath)
            return fm.fileExists(atPath: p) ? URL(fileURLWithPath: p) : nil
        }

        let relative = String(dylibPath.dropFirst("@rpath/".count))

        // 1. 二进制自己的 LC_RPATH
        for rp in rpaths {
            let candidate = expand(rp) + "/" + relative
            if fm.fileExists(atPath: candidate) { return URL(fileURLWithPath: candidate) }
        }
        // 2. 宿主 + 插件包提供的搜索根
        for root in searchRoots {
            let candidate = root.path + "/" + relative
            if fm.fileExists(atPath: candidate) { return URL(fileURLWithPath: candidate) }
        }
        return nil
    }
}
