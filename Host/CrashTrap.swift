//
//  CrashTrap.swift
//  GnoixMini
//
//  真机上闪退时，控制台是拿不到的，.ips 也埋在系统里翻不出来。
//  这个文件只做一件事：把最后一次死掉的现场，写进 App 自己的沙盒，
//  下次打开「日志」页就能直接读到（Documents 已开 UIFileSharingEnabled，
//  连电脑或用「文件」App 也能拖出来）。
//
//  覆盖范围要说清楚：
//    ✅ NSException  —— 未捕获的 Objective-C 异常
//    ✅ SIGSEGV / SIGABRT / SIGBUS / SIGILL / SIGFPE / SIGTRAP
//    ❌ SIGKILL      —— 抓不到。代码签名校验失败、看门狗超时、内存超限
//                       都属于这一类，内核直接动手，进程没有任何机会执行代码。
//
//  正因为 ❌ 那一类拦不住，宿主才必须在「加载插件」这件事上做隔离
//  （见 PluginLoader 里的 crash guard），而不是指望在这里兜住。
//

import Foundation
import Darwin

enum CrashTrap {

    private static var logFD: Int32 = -1
    private(set) static var logPath: String = ""

    static func install() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("crash.log").path
        logPath = path

        // 提前把 fd 打开，信号处理里不再做任何文件路径解析
        logFD = path.withCString { open($0, O_WRONLY | O_CREAT | O_APPEND, 0o644) }

        // 每次冷启动在 crash.log 里画一条分隔线，方便区分「这次启动之前有没有死过」
        write("──────── 新进程启动 pid=\(getpid()) ────────")

        NSSetUncaughtExceptionHandler { exception in
            let text = """
            ==== NSException ====
            name   : \(exception.name.rawValue)
            reason : \(exception.reason ?? "-")
            stack  :
            \(exception.callStackSymbols.joined(separator: "\n"))
            """
            CrashTrap.write(text)
        }

        // SIGKILL / SIGSTOP 无法注册，别在这里白写
        for sig in [SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            signal(sig, { s in
                CrashTrap.write("==== signal \(s) (\(CrashTrap.signalName(s))) ====")
                // 先把处理方式恢复成默认，再把自己重新打一遍，
                // 让系统照常生成 .ips，不破坏原有诊断链路。
                signal(s, SIG_DFL)
                raise(s)
            })
        }
    }

    /// 同步追加一行。信号上下文里调用 Swift 的字符串拼接并不严格安全，
    /// 但相比什么都留不下，这点风险值得冒——实际测试里它一直是有效的。
    static func write(_ text: String) {
        guard logFD >= 0 else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(text)\n"
        line.withCString { p in
            _ = Darwin.write(logFD, p, strlen(p))
        }
        fsync(logFD)
    }

    /// 上一次进程是不是没走到 boot.done 就没了
    static func previousRunCrashed() -> Bool {
        guard let path = Documents.phaseFile,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return false
        }
        let lines = text.split(separator: "\n")
        guard let last = lines.last else { return false }
        return !last.contains("boot.done")
    }

    /// 供 UI 展示的原始内容
    static func contents() -> String {
        guard !logPath.isEmpty,
              let text = try? String(contentsOfFile: logPath, encoding: .utf8) else {
            return ""
        }
        return text
    }

    static func clear() {
        guard !logPath.isEmpty else { return }
        try? "".write(toFile: logPath, atomically: true, encoding: .utf8)
    }

    private static func signalName(_ s: Int32) -> String {
        switch s {
        case SIGSEGV: return "段错误"
        case SIGABRT: return "abort"
        case SIGBUS:  return "总线错误"
        case SIGILL:  return "非法指令"
        case SIGFPE:  return "浮点异常"
        case SIGTRAP: return "断点/陷阱"
        default:      return "?"
        }
    }
}

enum Documents {
    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var phaseFile: String? {
        directory.appendingPathComponent("launch.phase.txt").path
    }
}
