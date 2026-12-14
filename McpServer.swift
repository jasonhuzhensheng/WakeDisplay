// Copyright (c) 2026 Jason Hu (胡震生) — GPL-3.0-or-later. The WakeDisplay name and logo are not covered, see TRADEMARKS.md
// MCP 入口（MCP-SPEC：~/.claude/snippets/MCP-SPEC.md）：`WakeDisplay --mcp` 走标准输入输出，不开窗口、不出菜单栏图标。
// 查询（显示器、分辨率、当前显示模式）在 --mcp 进程里直接读；会改显示设置的都先预览，带 confirm: true 才执行，
// 交给正在运行的 WakeDisplay（wakedisplay:// 地址，没开就在后台拉起），因为显示模式、户外模式的伽马表跟着 App 进程走。
import Cocoa

enum WakeMCP {
    static let name = "wakedisplay"

    /// main.swift 最前面调用：带 --mcp / --tool / --tools 时不返回
    static func handle() {
        guard CommandLine.arguments.contains(where: { $0 == "--mcp" || $0 == "--tool" || $0 == "--tools" }) else { return }
        McpKit.caller = name
        McpKit.uses = []
        McpKit.handleCommandLine(name: name, title: "WakeDisplay", version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            instructions: "WakeDisplay：菜单栏显示器工具。能列出接着的显示器和它们的分辨率、唤醒不亮的外接屏、切换显示模式（阅读 / 墨水屏 / 编程 / 电影 / 游戏 / 全屏黑白）、改分辨率、开关户外模式（内建屏提亮）。先调 list_displays 看有哪些屏和编号；改设置的工具不带 confirm 只预览。",
            tools: tools)
    }

    // MARK: 工具

    static var tools: [McpTool] { [
        McpTool(name: "list_displays",
                description: "列出接着的显示器：编号、名字、内建 / 外接、主屏、当前分辨率（逻辑 / 像素）、刷新率、是否 HiDPI、是否休眠，以及 WakeDisplay 正在用的显示模式、户外模式、清晰缩放、阻止休眠。瞬间返回。",
                meta: ["capability": "查显示器"]) { _ in
            .json(displaysInfo())
        },
        McpTool(name: "list_resolutions",
                description: "列出某块显示器能用的分辨率（含系统隐藏的 HiDPI 模式），标出当前用的那个。display：编号或名字的一部分，默认第一块外接屏（没有就内建屏）。",
                properties: ["display": .string("显示器编号或名字的一部分（list_displays 里看），默认第一块外接屏")],
                meta: ["capability": "查分辨率"]) { a in
            guard let d = pick(a.string("display")).first else { return .fail("没找到这块显示器：\(a.string("display") ?? "")") }
            let cur = CGDisplayCopyDisplayMode(target(d))
            let list = scaleModes(for: target(d)).map { m -> [String: Any] in
                ["size": "\(m.w)x\(m.h)", "hidpi": m.hidpi, "hz": m.hz,
                 "current": cur.map { $0.width == m.w && $0.height == m.h && ($0.pixelWidth > $0.width) == m.hidpi } ?? false]
            }
            return .json(["display": d, "name": displayName(d), "sharpScaling": sharpOn(d), "modes": list])
        },
        McpTool(name: "wake_displays",
                description: "唤醒系统看得见、却不亮的外接显示器（声明用户活动 + DDC 开机指令 + 重新探测，不闪屏，约 2 秒）。force: true 是「强制重置」：所有屏先休眠再唤醒、镜像开关一次，屏幕会闪，要带 confirm: true 才执行。",
                properties: ["force": .boolean("强制重置（屏幕会闪），默认 false"),
                             "confirm": .boolean("只有 force: true 时需要：true 才真的强制重置")],
                readOnly: false, destructive: false, meta: ["capability": "唤醒显示器"]) { a in
            if a.bool("force") == true {
                guard a.bool("confirm") == true else {
                    return .text("预览：将强制重置所有显示器（先全部休眠再唤醒，再镜像开 / 关一次），屏幕会闪一下。确认请带 confirm: true。")
                }
                guard sendToApp("reset") else { return .fail("没能把指令交给 WakeDisplay") }
                return .text("已让 WakeDisplay 强制重置显示器，几秒后生效。")
            }
            declareUserActivity(); ddcPowerOn(); probeDisplays()
            usleep(1_500_000)
            ddcPowerOn(); probeDisplays(); declareUserActivity()
            let asleep = onlineIDs().filter { CGDisplayIsAsleep($0) != 0 }.map(displayName)
            return .text(asleep.isEmpty ? "已发唤醒指令，现在没有在休眠的显示器。" : "已发唤醒指令，仍在休眠：\(asleep.joined(separator: "、"))。可以再试 force: true。")
        },
        McpTool(name: "set_display_mode",
                description: "切换显示模式（改屏幕色调）：original 原色、reading 阅读（暖色少蓝光）、eink 墨水屏、coding 编程、movie 电影、gaming 游戏（同时拉满刷新率）；grayscale_on / grayscale_off 是所有屏真黑白。由 WakeDisplay 应用，它退出时会恢复原色。不带 confirm 只预览。",
                properties: ["mode": .enumeration(["original", "reading", "eink", "coding", "movie", "gaming", "grayscale_on", "grayscale_off"], "显示模式"),
                             "display": .string("显示器编号或名字的一部分；写 all 表示所有屏。默认鼠标所在的屏。grayscale_* 不看这一项"),
                             "confirm": .boolean("true 才真的切换；不带只预览")],
                required: ["mode"], readOnly: false, meta: ["capability": "调显示模式"]) { a in
            let mode = a.string("mode") ?? ""
            let st = appState()
            if mode.hasPrefix("grayscale") {
                let on = mode == "grayscale_on"
                guard a.bool("confirm") == true else {
                    return .text("预览：将把所有屏幕\(on ? "切成真黑白（墨水屏色调）" : "恢复彩色")。现在：\((st["grayAll"] as? Bool) == true ? "黑白" : "彩色")。确认请带 confirm: true。")
                }
                guard sendToApp("grayscale?on=\(on ? 1 : 0)") else { return .fail("没能把指令交给 WakeDisplay") }
                return .json(["done": true, "state": waitState()])
            }
            guard ["original", "reading", "eink", "coding", "movie", "gaming"].contains(mode) else { return .fail("mode 不对：\(mode)") }
            let arg = a.string("display")
            let ds = arg?.lowercased() == "all" ? onlineIDs() : (arg == nil ? [mouseDisplay()].compactMap { $0 } : pick(arg))
            guard !ds.isEmpty else { return .fail("没找到这块显示器：\(arg ?? "")") }
            let modes = st["modes"] as? [String: String] ?? [:]
            let lines = ds.map { "\(displayName($0))（\($0)）：\(modes[String($0)] ?? "original") → \(mode)" }
            guard a.bool("confirm") == true else {
                return .text("预览：将切换显示模式\n" + lines.joined(separator: "\n") + "\n确认请带 confirm: true。")
            }
            for d in ds { guard sendToApp("mode?display=\(d)&mode=\(mode)") else { return .fail("没能把指令交给 WakeDisplay") } }
            return .json(["done": lines, "state": waitState()])
        },
        McpTool(name: "set_resolution",
                description: "改某块显示器的分辨率 / 缩放（和系统设置里「更大文本 / 更小文本」一样）。size 写 list_resolutions 里的值，如 \"1920x1080\"；hidpi 默认优先清晰（HiDPI）模式。由 WakeDisplay 应用并记住这块屏的设置。不带 confirm 只预览。",
                properties: ["display": .string("显示器编号或名字的一部分，默认第一块外接屏"),
                             "size": .string("逻辑分辨率，如 1920x1080"),
                             "hidpi": .boolean("要 HiDPI（清晰）模式，默认有就用"),
                             "confirm": .boolean("true 才真的改；不带只预览")],
                required: ["size"], readOnly: false, meta: ["capability": "调分辨率"]) { a in
            guard let d = pick(a.string("display")).first else { return .fail("没找到这块显示器：\(a.string("display") ?? "")") }
            let parts = (a.string("size") ?? "").lowercased().replacingOccurrences(of: "×", with: "x").split(separator: "x").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 2 else { return .fail("size 要写成 1920x1080") }
            let all = scaleModes(for: target(d)).filter { $0.w == parts[0] && $0.h == parts[1] }
            let want = a.bool("hidpi")
            guard let m = all.first(where: { want == nil ? $0.hidpi : $0.hidpi == want }) ?? (want == nil ? all.first : nil) else {
                return .fail("\(displayName(d)) 没有 \(parts[0])x\(parts[1])\(want == true ? " HiDPI" : "") 这个模式，先用 list_resolutions 看看")
            }
            let cur = CGDisplayCopyDisplayMode(target(d)).map { "\($0.width)x\($0.height)\($0.pixelWidth > $0.width ? " HiDPI" : "")" } ?? "?"
            let to = "\(m.w)x\(m.h)\(m.hidpi ? " HiDPI" : "") \(m.hz)Hz"
            guard a.bool("confirm") == true else {
                return .text("预览：\(displayName(d))（\(d)）分辨率 \(cur) → \(to)。确认请带 confirm: true。")
            }
            guard sendToApp("resolution?display=\(d)&w=\(m.w)&h=\(m.h)&hidpi=\(m.hidpi ? 1 : 0)&hz=\(m.hz)") else { return .fail("没能把指令交给 WakeDisplay") }
            usleep(1_500_000)
            let now = CGDisplayCopyDisplayMode(target(d)).map { "\($0.width)x\($0.height)\($0.pixelWidth > $0.width ? " HiDPI" : "")" } ?? "?"
            return .text("已改：\(displayName(d)) 现在是 \(now)。")
        },
        McpTool(name: "set_outdoor_mode",
                description: "开关户外模式：MacBook 内建屏亮度拉满，XDR 屏再借 HDR 余量提亮约 1.6 倍，阳光下看得清；关掉恢复原亮度。由 WakeDisplay 应用。不带 confirm 只预览。",
                properties: ["on": .boolean("true 打开，false 关闭"),
                             "confirm": .boolean("true 才真的切换；不带只预览")],
                required: ["on"], readOnly: false, meta: ["capability": "户外模式"]) { a in
            let on = a.bool("on") ?? true
            guard builtinDisplay() != nil else { return .fail("这台 Mac 没有内建屏（或合着盖），户外模式用不了") }
            let now = (appState()["outdoor"] as? Bool) == true
            guard a.bool("confirm") == true else {
                return .text("预览：户外模式 \(now ? "开" : "关") → \(on ? "开" : "关")\(now == on ? "（不用变）" : "")。确认请带 confirm: true。")
            }
            if now == on { return .text("户外模式已经是\(on ? "开" : "关")的，没动。") }
            guard sendToApp("outdoor?on=\(on ? 1 : 0)") else { return .fail("没能把指令交给 WakeDisplay") }
            return .json(["done": true, "state": waitState()])
        },
    ] }

    // MARK: 帮手

    static func onlineIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return ids.prefix(Int(n)).filter { !isVirtual($0) }
    }

    /// 编号或名字的一部分；不写就第一块外接屏，没有外接屏就内建屏
    static func pick(_ s: String?) -> [CGDirectDisplayID] {
        let all = onlineIDs()
        guard let s, !s.isEmpty else { return [physicalExternals().first ?? builtinDisplay() ?? CGMainDisplayID()] }
        if let n = UInt32(s), all.contains(n) { return [n] }
        return all.filter { displayName($0).localizedCaseInsensitiveContains(s) }
    }

    static func mouseDisplay() -> CGDirectDisplayID? {
        let p = NSEvent.mouseLocation
        let s = NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main
        return s?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    /// 开着清晰缩放时，分辨率改在虚拟屏上
    static func target(_ d: CGDirectDisplayID) -> CGDirectDisplayID {
        if let v = (appState()["sharp"] as? [String: Any])?[String(d)] as? Int { return CGDirectDisplayID(v) }
        return d
    }
    static func sharpOn(_ d: CGDirectDisplayID) -> Bool { target(d) != d }

    static func displaysInfo() -> [String: Any] {
        let st = appState()
        let modes = st["modes"] as? [String: String] ?? [:]
        let list = onlineIDs().map { d -> [String: Any] in
            var o: [String: Any] = ["id": d, "name": displayName(d), "builtin": CGDisplayIsBuiltin(d) != 0,
                                    "main": CGDisplayIsMain(d) != 0, "asleep": CGDisplayIsAsleep(d) != 0,
                                    "mirrored": CGDisplayIsInMirrorSet(d) != 0, "mode": modes[String(d)] ?? "original",
                                    "sharpScaling": sharpOn(d)]
            if let m = CGDisplayCopyDisplayMode(target(d)) {
                o["resolution"] = "\(m.width)x\(m.height)"; o["pixels"] = "\(m.pixelWidth)x\(m.pixelHeight)"
                o["hidpi"] = m.pixelWidth > m.width; o["hz"] = Int(m.refreshRate.rounded())
            }
            return o
        }
        return ["displays": list, "appRunning": appRunning(), "outdoor": st["outdoor"] as? Bool ?? false,
                "grayscaleAll": st["grayAll"] as? Bool ?? false, "preventSleep": st["preventSleep"] as? Bool ?? false]
    }

    static func appRunning() -> Bool {
        let me = getpid()
        return NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.jason.wakedisplay")
            .contains { $0.processIdentifier != me && !$0.isTerminated }
    }

    /// 正在运行的 WakeDisplay 写的状态（显示模式、户外模式……）；App 没开就是空的（这些设置都已恢复）
    static func appState() -> [String: Any] {
        guard appRunning(), let d = FileManager.default.contents(atPath: WakeState.path),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    static func waitState() -> [String: Any] {
        usleep(1_200_000)
        var s = appState(); s.removeValue(forKey: "sharp")
        return s
    }

    /// 把指令交给正在运行的 WakeDisplay（没开就在后台拉起，不抢焦点）
    static func sendToApp(_ cmd: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-a", Bundle.main.bundlePath, "wakedisplay://" + cmd]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

/// App 把自己当前的显示状态写到文件里，给 --mcp 进程查
enum WakeState {
    static let path = NSHomeDirectory() + "/Library/Application Support/WakeDisplay/state.json"
    private static var last = Data()
    static func save(preventSleep: Bool) {
        var sharp: [String: Int] = [:]
        for (p, v) in hidpiVirtuals { sharp[String(p)] = Int(v.displayID) }
        let o: [String: Any] = ["modes": Dictionary(uniqueKeysWithValues: EInk.modes.map { (String($0.key), name($0.value)) }),
                                "grayAll": EInk.grayAll, "outdoor": outdoor.isOn, "preventSleep": preventSleep, "sharp": sharp]
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: .sortedKeys), d != last else { return }
        last = d
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    static func name(_ m: ScreenMode) -> String { ["reading", "eink", "coding", "movie", "gaming"][m.rawValue - 1] }
    static func mode(_ s: String) -> ScreenMode? { ["reading", "eink", "coding", "movie", "gaming"].firstIndex(of: s).flatMap { ScreenMode(rawValue: $0 + 1) } }
}
