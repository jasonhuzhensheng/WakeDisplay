// Copyright (c) 2026 Jason Hu (胡震生) — GPL-3.0-or-later. The WakeDisplay name and logo are not covered, see TRADEMARKS.md
// McpKit.swift — 给 Jason 的 App 加 MCP 的通用代码（自包含，只依赖 Foundation / ImageIO）。
// 规范见同目录 MCP-SPEC.md。样板实现：AI作图（~/Documents/AI project/AI作图moss）。
// 调别的 App：文件末尾 McpKit.callApp / callCLI（先走 MCP网关，不通再直连并补报，规范第 9 节）；队列窗口见 McpQueue.swift。
//
// 用法（main 或 App.init 的最前面）：
//   if CommandLine.arguments.contains("--mcp") {
//       McpKit.serve(name: "diskclean", title: "AI磁盘清理", version: "1.0",
//                    instructions: "……什么时候用、先调哪个工具……",
//                    tools: [
//                        McpTool(name: "scan", description: "……", properties: ["path": .string("要扫描的目录")]) { args in
//                            .text(try doScan(args.string("path") ?? NSHomeDirectory()))
//                        },
//                    ])
//   }
//   // App 里的「设置 → MCP 接入」：McpKit.installClaude(name:) 一键写入 Claude Code + Claude 桌面版
//
// 同一套工具同时提供命令行（推荐写法，替代上面的 if）：
//   McpKit.handleCommandLine(name: ..., title: ..., version: ..., instructions: ..., tools: [...])
//   放在 main / App.init 最前面：带 --mcp 进 MCP 模式，带 --tool / --tools 跑命令行后退出，都没有就直接返回、照常启动 App。
//     App --tools                                列出工具和参数
//     App --tool scan path=~/Downloads limit=20  调一个工具（值按 JSON 解析：数字、true/false、[..] 数组，其余当字符串）
//     App --tool scan --args '{"path":"/tmp"}'   用 JSON 传参数
//     App --tool scan ... --json                 输出完整结果 JSON（脚本用）
//   改东西的工具同样先预览，带 confirm=true 才执行。出错退出码 1；图片保存到临时目录并打印路径。
//
// 工具需要 App 正在运行的状态时：App 开一个 127.0.0.1 的本机接口，工具里用 McpKit.request(...) 调它，
// 连不上会用 bundleID 在后台打开 App 再重试（同 AI作图）。

import Foundation
import ImageIO

// MARK: - 工具定义

enum McpParam {
    case string(String), integer(String), number(String), boolean(String)
    case stringArray(String)
    case enumeration([String], String)

    var schema: [String: Any] {
        switch self {
        case .string(let d): return ["type": "string", "description": d]
        case .integer(let d): return ["type": "integer", "description": d]
        case .number(let d): return ["type": "number", "description": d]
        case .boolean(let d): return ["type": "boolean", "description": d]
        case .stringArray(let d): return ["type": "array", "items": ["type": "string"], "description": d]
        case .enumeration(let v, let d): return ["type": "string", "enum": v, "description": d]
        }
    }
}

struct McpArgs {
    let raw: [String: Any]
    func string(_ k: String) -> String? { raw[k] as? String }
    func int(_ k: String) -> Int? { (raw[k] as? Int) ?? (raw[k] as? Double).map(Int.init) ?? (raw[k] as? String).flatMap(Int.init) }
    func double(_ k: String) -> Double? { (raw[k] as? Double) ?? (raw[k] as? Int).map(Double.init) }
    func bool(_ k: String) -> Bool? { (raw[k] as? Bool) ?? (raw[k] as? String).map { $0 == "true" } }
    func strings(_ k: String) -> [String] { raw[k] as? [String] ?? [] }
}

struct McpResult {
    var content: [[String: Any]]
    var isError = false
    /// 结果的 _meta（例如用量），调用方不认就忽略
    var meta: [String: Any]? = nil

    static func text(_ s: String) -> McpResult { McpResult(content: [["type": "text", "text": s]]) }
    static func fail(_ s: String) -> McpResult { McpResult(content: [["type": "text", "text": s]], isError: true) }
    static func json(_ o: Any) -> McpResult { .text(McpKit.pretty(o)) }
    /// 文字 + 若干张图片预览（长边 ≤1280 的 JPEG）
    static func images(_ s: String, paths: [String], max: Int = 4) -> McpResult {
        var c: [[String: Any]] = [["type": "text", "text": s]]
        for p in paths.prefix(max) { if let b = McpKit.jpegPreview(p) { c.append(["type": "image", "mimeType": "image/jpeg", "data": b]) } }
        return McpResult(content: c)
    }

    var dict: [String: Any] {
        var d: [String: Any] = isError ? ["content": content, "isError": true] : ["content": content]
        if let m = meta { d["_meta"] = m }
        return d
    }
}

struct McpTool {
    let name: String
    let description: String
    let properties: [String: McpParam]
    let required: [String]
    /// 只读工具：查询类为 true；会改东西（删除、发送、写入）的必须为 false
    let readOnly: Bool
    /// 工具的 _meta：capability（能力的中文短名，例如「出图」「文字分析」，见 MCP-SPEC 第 10 节）、queue（长任务，进网关队列）
    let meta: [String: Any]
    /// 会改东西、但不毁东西的动作（打开 App、播放、开始下载）写 false：不用 confirm 也合规（MCP-SPEC 10j 第 4 条）。
    /// 不写就跟 readOnly 反着来：会改东西的默认算「毁东西」，要先预览、带 confirm 才执行
    let destructive: Bool?
    let run: (McpArgs) throws -> McpResult

    init(name: String, description: String, properties: [String: McpParam] = [:], required: [String] = [],
         readOnly: Bool = true, destructive: Bool? = nil, meta: [String: Any] = [:], run: @escaping (McpArgs) throws -> McpResult) {
        self.name = name; self.description = description; self.properties = properties
        self.required = required; self.readOnly = readOnly; self.destructive = destructive; self.meta = meta; self.run = run
    }

    var schema: [String: Any] {
        var input: [String: Any] = ["type": "object", "properties": properties.mapValues { $0.schema }]
        if !required.isEmpty { input["required"] = required }
        var o: [String: Any] = ["name": name, "description": description, "inputSchema": input,
                                "annotations": ["readOnlyHint": readOnly, "destructiveHint": readOnly ? false : (destructive ?? true)]]
        if !meta.isEmpty { o["_meta"] = meta }
        return o
    }
}

// MARK: - 服务端

enum McpKit {
    nonisolated(unsafe) private static var info: [String: Any] = [:]
    nonisolated(unsafe) private static var instructions = ""
    nonisolated(unsafe) private static var tools: [McpTool] = []

    /// 标准输入输出模式：读一行 JSON-RPC、回一行。stdout 只能写协议消息，日志一律写 stderr。
    static func serve(name: String, title: String, version: String, instructions: String, tools: [McpTool]) -> Never {
        if caller.isEmpty { caller = name }
        configure(name: name, title: title, version: version, instructions: instructions, tools: tools)
        registerWithGateway(name: name, title: title, version: version, tools: tools)
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty, let d = line.data(using: .utf8),
                  let msg = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            if let out = handle(msg), let o = try? JSONSerialization.data(withJSONObject: out) {
                FileHandle.standardOutput.write(o + Data("\n".utf8))
            }
        }
        exit(0)
    }

    /// 只配置不进循环：给 App 自己的 HTTP /mcp 端点用，收到请求后调 handle(_:)
    static func configure(name: String, title: String, version: String, instructions: String, tools: [McpTool]) {
        info = ["name": name, "title": title, "version": version]
        self.instructions = instructions
        self.tools = tools
    }

    /// 处理一条 JSON-RPC 消息；通知（没有 id）返回 nil
    static func handle(_ msg: [String: Any]) -> [String: Any]? {
        guard let id = msg["id"] else { return nil }
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            result = ["protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                      "capabilities": ["tools": [:]], "serverInfo": info, "instructions": instructions]
        case "tools/list":
            result = ["tools": tools.map(\.schema)]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            guard let t = tools.first(where: { $0.name == name }) else { result = McpResult.fail("未知工具 \(name)").dict; break }
            do { result = try t.run(McpArgs(raw: params["arguments"] as? [String: Any] ?? [:])).dict }
            catch { result = McpResult.fail("出错：\(error.localizedDescription)").dict }
        case "ping":
            result = [:]
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "未知方法 \(method)"]]
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

    // MARK: 命令行入口（同一套工具）

    /// 带 --mcp：进 MCP 模式（不返回）；带 --tool / --tools：跑命令行并退出；都没有：直接返回，照常启动 App。
    static func handleCommandLine(name: String, title: String, version: String, instructions: String,
                                  tools: @autoclosure () -> [McpTool]) {
        if caller.isEmpty { caller = name }   // 调别的 App 时报自己的名字
        let argv = CommandLine.arguments
        if argv.contains("--mcp") { serve(name: name, title: title, version: version, instructions: instructions, tools: tools()) }
        guard argv.contains("--tool") || argv.contains("--tools") else { return }
        configure(name: name, title: title, version: version, instructions: instructions, tools: tools())
        exit(runCLI(Array(argv.dropFirst())))
    }

    static func runCLI(_ argv: [String]) -> Int32 {
        let out = FileHandle.standardOutput
        func say(_ s: String) { out.write(Data((s + "\n").utf8)) }

        if argv.contains("--tools") || argv.last == "--tool" {
            say("\(info["title"] ?? "")（\(info["name"] ?? "")）的工具：\n")
            for t in tools {
                let req = Set(t.required)
                say("\(t.name)\(t.readOnly ? "" : "  [会改东西：先预览，confirm=true 才执行]")")
                say("  \(t.description.replacingOccurrences(of: "\n", with: "\n  "))")
                for (k, p) in t.properties.sorted(by: { $0.key < $1.key }) {
                    let s = p.schema
                    say("    \(k)=<\(s["type"] ?? "")>\(req.contains(k) ? "（必填）" : "")  \(s["description"] ?? "")")
                }
                say("")
            }
            return 0
        }

        guard let i = argv.firstIndex(of: "--tool"), i + 1 < argv.count else { log("用法：--tool <工具名> [参数=值…] [--args JSON] [--json]"); return 2 }
        let name = argv[i + 1]
        guard let tool = tools.first(where: { $0.name == name }) else {
            log("未知工具 \(name)。可用：\(tools.map(\.name).joined(separator: "、"))"); return 2
        }
        var args: [String: Any] = [:]
        var jsonOut = false
        var rest = Array(argv[(i + 2)...])
        while !rest.isEmpty {
            let a = rest.removeFirst()
            if a == "--json" { jsonOut = true; continue }
            if a == "--args", !rest.isEmpty {
                let s = rest.removeFirst()
                guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { log("--args 不是 JSON 对象"); return 2 }
                args.merge(o) { _, b in b }
                continue
            }
            guard let eq = a.firstIndex(of: "=") else { log("参数要写成 名=值：\(a)"); return 2 }
            let k = String(a[..<eq]), v = String(a[a.index(after: eq)...])
            args[k] = parseValue(v, type: tool.properties[k]?.schema["type"] as? String)
        }
        if let missing = tool.required.first(where: { args[$0] == nil }) { log("缺少必填参数 \(missing)"); return 2 }

        let result: McpResult
        do { result = try tool.run(McpArgs(raw: args)) } catch { result = .fail("出错：\(error.localizedDescription)") }

        if jsonOut {
            say(pretty(result.dict))
        } else {
            for c in result.content {
                if c["type"] as? String == "text", let t = c["text"] as? String { say(t) }
                else if c["type"] as? String == "image", let b = c["data"] as? String, let d = Data(base64Encoded: b) {
                    let ext = (c["mimeType"] as? String)?.contains("png") == true ? "png" : "jpg"
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(info["name"] ?? "mcp")-\(UUID().uuidString.prefix(8)).\(ext)")
                    try? d.write(to: url)
                    say("[图片] \(url.path)")
                }
            }
        }
        return result.isError ? 1 : 0
    }

    /// 在 ~/.local/bin/<name> 装一个短命令：`<name> <工具> 参数=值…`、`<name> --tools`。
    /// 只是转发到 App 可执行文件，App 挪位置或重装后再调一次即可。已有同名的非本工具文件时不覆盖并抛错。
    static func installCLI(name: String) throws {
        let dir = NSHomeDirectory() + "/.local/bin"
        let path = dir + "/" + name
        let marker = "# McpKit CLI shim"
        if let old = try? String(contentsOfFile: path, encoding: .utf8), !old.contains(marker) {
            throw NSError(domain: "McpKit", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(path) 已存在且不是 McpKit 装的，没有覆盖"])
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        \(marker)（\(info["title"] ?? name)）
        APP='\(executable.replacingOccurrences(of: "'", with: "'\\''"))'
        case "$1" in
          ""|-h|--help|--tools) exec "$APP" --tools ;;
          --*) exec "$APP" "$@" ;;
          *) exec "$APP" --tool "$@" ;;
        esac

        """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    static func uninstallCLI(name: String) {
        let path = NSHomeDirectory() + "/.local/bin/" + name
        if let s = try? String(contentsOfFile: path, encoding: .utf8), s.contains("# McpKit CLI shim") {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// 命令行值：按参数类型转换；没有类型时尝试 JSON（数字、布尔、数组），否则当字符串。~ 开头展开成家目录。
    static func parseValue(_ v: String, type: String?) -> Any {
        let s = v.hasPrefix("~") ? (v as NSString).expandingTildeInPath : v
        switch type {
        case "string": return s
        case "integer": return Int(s) ?? s
        case "number": return Double(s) ?? s
        case "boolean": return ["true", "1", "yes", "y"].contains(s.lowercased())
        case "array":
            if let a = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [Any] { return a }
            return s.split(separator: ",").map { String($0).hasPrefix("~") ? (String($0) as NSString).expandingTildeInPath : String($0) }
        default:
            if let o = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed), !(o is String) { return o }
            return s
        }
    }

    // MARK: 调用正在运行的 App（本机接口）

    /// 请求 App 的 127.0.0.1 接口；连不上就用 bundleID 在后台打开 App（不弹窗口），最多等 wait 秒
    static func request(port: UInt16, _ path: String, body: [String: Any]? = nil, bundleID: String? = nil,
                        timeout: Double = 30, wait: Int = 40) -> [String: Any]? {
        if let r = http(port: port, path, body: body, timeout: timeout) { return r }
        guard let bundleID else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-j", "-b", bundleID, "--args", "--background"]   // 后台拉起：不弹窗口、不抢焦点
        try? p.run(); p.waitUntilExit()
        for _ in 0..<wait {
            Thread.sleep(forTimeInterval: 1)
            if let r = http(port: port, path, body: body, timeout: timeout) { return r }
        }
        return nil
    }

    static func http(port: UInt16, _ path: String, body: [String: Any]?, timeout: Double = 30) -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        if let body {
            req.httpMethod = "POST"
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: [String: Any]?
        URLSession.shared.dataTask(with: req) { d, _, _ in
            if let d { out = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
            sem.signal()
        }.resume()
        sem.wait()
        return out
    }

    // MARK: 工具函数

    static func pretty(_ o: Any) -> String {
        guard JSONSerialization.isValidJSONObject(o),
              let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return "\(o)" }
        return String(decoding: d, as: UTF8.self)
    }

    static func jpegPreview(_ path: String, maxPixel: Int = 1280) -> String? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }

    // MARK: - 一键接入 Claude

    static var executable: String { Bundle.main.executablePath ?? CommandLine.arguments[0] }
    static var claudeCodeConfig: String { NSHomeDirectory() + "/.claude.json" }
    static var claudeDesktopConfig: String { NSHomeDirectory() + "/Library/Application Support/Claude/claude_desktop_config.json" }

    static func isInstalled(name: String, config: String) -> Bool {
        guard let d = FileManager.default.contents(atPath: config),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
        return (o["mcpServers"] as? [String: Any])?[name] != nil
    }

    /// 写入 Claude Code（用户级）和 Claude 桌面版。改前在同目录备份 .<name>-backup。
    /// 只增改自己这一项，其他内容原样保留；文件不是合法 JSON 就不动并抛错。
    /// Claude Code 优先用它自己的 `claude mcp add` 命令（~/.claude.json 正在被 Claude Code 频繁读写，直接改容易被覆盖），
    /// 找不到 claude 命令才直接改文件。
    static func installClaude(name: String, args: [String] = ["--mcp"]) throws {
        _ = claudeCLI(["mcp", "remove", "-s", "user", name])
        if claudeCLI(["mcp", "add", "-s", "user", name, "--", executable] + args) != 0 {
            try upsert(path: claudeCodeConfig, name: name, entry: ["type": "stdio", "command": executable, "args": args], desktop: false)
        }
        try upsert(path: claudeDesktopConfig, name: name, entry: ["command": executable, "args": args], desktop: true)
    }

    /// 一键接入（MCP-SPEC 第 6 节）：登记到网关，不改 Claude 配置。网关没开就先在后台拉起来。返回是否登记成功。
    @discardableResult
    static func installGateway(name: String, title: String, version: String = "", args: [String] = ["--mcp"]) -> Bool {
        if !gatewayUp() { launchGateway(); for _ in 0..<20 where !gatewayUp() { Thread.sleep(forTimeInterval: 0.5) } }
        var body: [String: Any] = ["name": name, "title": title, "version": version, "command": executable, "args": args, "uses": uses]
        if let b = Bundle.main.bundleIdentifier { body["bundleID"] = b }
        if let u = urlScheme { body["urlScheme"] = u }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(gatewayPort)/api/register")!, timeoutInterval: 5)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        gatewayAuthorize(&req)
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        URLSession.shared.dataTask(with: req) { d, _, _ in
            if let d, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { ok = (o["ok"] as? Bool) == true }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 6)
        return ok
    }

    /// 已经登记到网关了吗（看网关清单 apps.json，网关没开也能看）
    static func isRegisteredWithGateway(name: String) -> Bool {
        guard let d = FileManager.default.contents(atPath: NSHomeDirectory() + "/Library/Application Support/MCPGateway/apps.json"),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return false }
        return o[name] != nil
    }

    static func uninstallClaude(name: String) throws {
        if claudeCLI(["mcp", "remove", "-s", "user", name]) != 0 {
            try upsert(path: claudeCodeConfig, name: name, entry: nil, desktop: false)
        }
        try upsert(path: claudeDesktopConfig, name: name, entry: nil, desktop: true)
    }

    /// 运行 claude 命令，返回退出码；找不到命令返回 -1
    @discardableResult
    static func claudeCLI(_ args: [String]) -> Int32 {
        let home = NSHomeDirectory()
        guard let bin = [home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return -1 }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func upsert(path: String, name: String, entry: [String: Any]?, desktop: Bool) throws {
        let fm = FileManager.default
        if desktop {
            let dir = (path as NSString).deletingLastPathComponent
            guard fm.fileExists(atPath: dir) else { return }   // 没装 Claude 桌面版
        }
        var root: [String: Any] = [:]
        if let d = fm.contents(atPath: path), !d.isEmpty {
            guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                throw NSError(domain: "McpKit", code: 1, userInfo: [NSLocalizedDescriptionKey: "配置文件不是有效的 JSON，没有改动：\(path)"])
            }
            root = o
            let bak = path + ".\(name)-backup"
            try? fm.removeItem(atPath: bak); try? fm.copyItem(atPath: path, toPath: bak)
        } else if entry == nil { return }
        var servers = root["mcpServers"] as? [String: Any] ?? [:]
        if let entry { servers[name] = entry } else { servers.removeValue(forKey: name) }
        root["mcpServers"] = servers
        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes])
        try out.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

// MARK: - 调用别的 App：先走 MCP 网关，网关不通再直连（规范第 9 节）
//
//   McpKit.caller = "aizuotu"                     // 启动时设一次：自己的 MCP 名（不设就用 serve/handleCommandLine 的 name）
//   let r = McpKit.callApp("aidizuo", "find_models", ["query": "qwen"])          // MCP
//   let r = McpKit.callCLI("modelshelf", ["find", "qwen", "--json"])            // 命令行（~/.local/bin 里 App 的命令）
//   r.ok / r.text / r.result / r.route（"gateway" 或 "direct"）/ r.jobId
//
// 网关（127.0.0.1:47840）开着：经网关调用，自动带上调用方和方式，长任务在网关里排队，可暂停 / 调顺序。
// 网关不通：直接调（MCP 按网关清单 apps.json 里登记的命令启动对方的 --mcp，没有再看 Claude 配置；CLI 直接跑），
//   同时在后台把网关拉起来，并把这次调用记到 ~/Library/Application Support/MCPGateway/spool/<caller>.jsonl，网关起来后自动补报。

extension McpKit {
    nonisolated(unsafe) static var caller = ""
    /// 这个 App 会用到哪些能力（依赖，登记进网关注册表），例如 ["出图", "文字分析"]
    nonisolated(unsafe) static var uses: [String] = []
    /// 任务页跳转地址的 scheme（MCP-SPEC 10f），例如 "aizuotu"（地址为 aizuotu://task/<编号>）
    nonisolated(unsafe) static var urlScheme: String? = nil
    /// 这个 App 的 --mcp 要 App 本身开着才能干活时设 true：网关会先在后台安静地拉起它（MCP-SPEC 10d）
    nonisolated(unsafe) static var needsApp: Bool? = nil
    /// 别人做完某件事后通知我（MCP-SPEC 10g 第 5 条），例如
    /// [["on": "下载模型", "tool": "model_downloaded", "args": ["repo": "{{args.repo}}", "path": "{{result.local_path}}"]]]
    /// 做事的一方也可以在工具 _meta 里写 "produces"（产出什么）和 "after"（做完通知谁），见规范 10g
    nonisolated(unsafe) static var notify: [[String: Any]] = []

    /// --mcp 启动时向网关登记自己（MCP-SPEC 10b）：能力、版本、依赖、启动方式。网关没开就算了，不耽误启动。
    static func registerWithGateway(name: String, title: String, version: String, tools: [McpTool]) {
        var caps: [String] = []
        for t in tools { if let c = t.meta["capability"] as? String, !caps.contains(c) { caps.append(c) } }
        var body: [String: Any] = ["name": name, "title": title, "version": version, "capabilities": caps, "uses": uses,
                                   "command": Bundle.main.executablePath ?? CommandLine.arguments[0],
                                   "args": Array(CommandLine.arguments.dropFirst())]
        if let b = Bundle.main.bundleIdentifier { body["bundleID"] = b }
        if let u = urlScheme { body["urlScheme"] = u }
        if let n = needsApp { body["needsApp"] = n }
        if !notify.isEmpty { body["notify"] = notify }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(gatewayPort)/api/register")!, timeoutInterval: 2)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        gatewayAuthorize(&req)
        URLSession.shared.dataTask(with: req) { d, _, _ in
            // 网关提示「这个能力已经有别人在做」时写到标准错误，开发时能看到
            if let d, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let h = o["hints"] as? [String], !h.isEmpty {
                FileHandle.standardError.write(Data(("网关提示：" + h.joined(separator: "；") + "\n").utf8))
            }
        }.resume()
    }
    static let gatewayPort: UInt16 = 47840
    /// 本机口令：网关每次启动生成，写操作和调用类接口要带（文件权限 600，只有本机这个用户能读）
    static var gatewayTokenPath: String { NSHomeDirectory() + "/Library/Application Support/MCPGateway/token" }
    static func gatewayAuthorize(_ req: inout URLRequest) {
        guard let t = try? String(contentsOfFile: gatewayTokenPath, encoding: .utf8) else { return }
        let tok = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tok.isEmpty { req.setValue("Bearer " + tok, forHTTPHeaderField: "Authorization") }
    }
    static let gatewayBundleID = "local.jason.mcpgateway"
    static var spoolDir: String { NSHomeDirectory() + "/Library/Application Support/MCPGateway/spool" }

    struct CallResult {
        var ok: Bool
        var text: String                 // MCP：结果里的文字；CLI：标准输出
        var result: [String: Any] = [:]  // MCP 完整结果
        var route = "gateway"            // gateway / direct
        var transport = "mcp"            // mcp / cli
        var jobId = ""
        var exitCode: Int32 = 0
        var stderr = ""
        var error = ""
        var provider = ""                // 按能力调用时：实际做事的 App
        var providerTool = ""
        var taskUrl = ""                 // 点一下跳到被调用 App 里这个任务（MCP-SPEC 10f）
        var handoff = ""                 // 一行标记：「出图 · 交给 ChatGPT · 完成」
        /// 文字按 JSON 解析（工具大多返回 JSON 文本）
        var json: Any? { try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) }
    }

    /// 看交出去的任务现在怎样（MCP-SPEC 10f）：status、progress、handoff「出图 · 交给 ChatGPT · 进行中 40%」、taskUrl。
    /// 按能力调用换了一家时，用 ref（自己的编号）也跟得上。网关不通返回 nil。
    static func jobStatus(jobId: String = "", ref: String = "") -> [String: Any]? {
        var c = URLComponents(string: "http://127.0.0.1:\(gatewayPort)/api/job")!
        c.queryItems = jobId.isEmpty ? [.init(name: "caller", value: caller), .init(name: "ref", value: ref)] : [.init(name: "id", value: jobId)]
        var req = URLRequest(url: c.url!); req.timeoutInterval = 3
        let sem = DispatchSemaphore(value: 0)
        var out: [String: Any]?
        URLSession.shared.dataTask(with: req) { d, _, _ in
            if let d, let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], (o["ok"] as? Bool) == true { out = o["job"] as? [String: Any] }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 4)
        return out
    }

    /// 网关开着吗（1.5 秒内回 /health）
    static func gatewayUp() -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(gatewayPort)/health") else { return false }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        var req = URLRequest(url: url, timeoutInterval: 1.5)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { _, r, _ in ok = (r as? HTTPURLResponse)?.statusCode == 200; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 2)
        return ok
    }

    /// 调别的 App 的 MCP 工具
    static func callApp(_ server: String, _ tool: String, _ args: [String: Any] = [:], timeout: Double = 900) -> CallResult {
        let me = caller.isEmpty ? "unknown-app" : caller
        let t0 = Date()
        if gatewayUp() {
            let (o, netErr) = gatewayPost(["caller": me, "server": server, "tool": tool, "args": args, "timeout": timeout], timeout: timeout + 30)
            if let o {
                let r = o["result"] as? [String: Any] ?? [:]
                return CallResult(ok: (o["ok"] as? Bool) ?? false, text: firstText(r), result: r, route: "gateway", transport: "mcp",
                                  jobId: o["jobId"] as? String ?? "", error: o["error"] as? String ?? "")
            }
            if !netErr { return CallResult(ok: false, text: "", error: "网关超时") }   // 已经交给网关的长任务不重复直连
        }
        launchGateway()
        var out: CallResult
        do {
            let r = try directMCP(server, tool, args, timeout: timeout)
            out = CallResult(ok: (r["isError"] as? Bool) != true, text: firstText(r), result: r, route: "direct", transport: "mcp")
        } catch {
            out = CallResult(ok: false, text: "", route: "direct", transport: "mcp", error: error.localizedDescription)
        }
        spool(["caller": me, "server": server, "tool": tool, "transport": "mcp", "args": args, "ok": out.ok,
               "ms": Date().timeIntervalSince(t0) * 1000, "result": String(out.text.prefix(600)), "error": out.error])
        return out
    }

    /// 按能力调用（MCP-SPEC 第 10 节）：只说要什么能力（「出图」「文字分析」…），由网关按首选顺序挑一家；
    /// 网关不通时用 fallback（自己直连，要填 provider / providerTool），没有就按本机缓存的 registry.json 找一家直连，事后补报。
    /// MCP-SPEC 10f：ref 是自己这边的任务编号，returnUrl 跳回自己这个任务（对方显示「来自 本 App」）；
    /// 结果的 taskUrl 点了跳到对方这个任务，handoff 是一行标记「出图 · 交给 ChatGPT · 完成」。
    /// wait: false 马上返回，之后用 jobStatus(ref:) 看「进行中 40%」。
    static func callCapability(_ capability: String, _ args: [String: Any] = [:], timeout: Double = 900,
                               ref: String = "", returnUrl: String = "", wait: Bool = true, private isPrivate: Bool? = nil,
                               fallback: (([String: Any]) -> CallResult)? = nil) -> CallResult {
        // isPrivate：私密任务只交给本机的提供者（MCP-SPEC 10.5）；nil = 按网关里这个 App 的设置 / 默认
        let me = caller.isEmpty ? "unknown-app" : caller
        let t0 = Date()
        if gatewayUp() {
            var body: [String: Any] = ["caller": me, "capability": capability, "args": args, "timeout": timeout]
            if !ref.isEmpty { body["ref"] = ref }
            if !returnUrl.isEmpty { body["returnUrl"] = returnUrl }
            if !wait { body["async"] = true }
            if let isPrivate { body["private"] = isPrivate }
            let (o, netErr) = gatewayPost(body, timeout: timeout + 60)
            if let o {
                let r = o["result"] as? [String: Any] ?? [:]
                var c = CallResult(ok: (o["ok"] as? Bool) ?? false, text: firstText(r), result: r, route: "gateway", transport: "mcp",
                                   jobId: o["jobId"] as? String ?? "", error: o["error"] as? String ?? "",
                                   provider: o["provider"] as? String ?? "", providerTool: o["providerTool"] as? String ?? "")
                c.taskUrl = o["taskUrl"] as? String ?? ""; c.handoff = o["handoff"] as? String ?? ""
                return c
            }
            if !netErr { return CallResult(ok: false, text: "", error: "网关超时") }
        }
        launchGateway()
        let reg = (try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/MCPGateway/registry.json")))) as? [String: Any] ?? [:]
        let cap = (reg["capabilities"] as? [String: Any])?[capability] as? [String: Any] ?? [:]
        var order = ((cap["callers"] as? [String: Any])?[me] as? [String]) ?? (cap["order"] as? [String]) ?? []
        // 私密：网关不通时也只直连本机的提供者，云端的跳过
        let regApps = reg["apps"] as? [String: [String: Any]] ?? [:]
        let priv = isPrivate ?? ((regApps[me]?["private"] as? Bool) ?? false)
        if priv {
            let cloud = Set(((cap["providers"] as? [[String: Any]]) ?? []).filter { ($0["where"] as? String) == "云端" }.compactMap { $0["key"] as? String })
            order = order.filter { k in !cloud.contains(k) && (regApps[String(k.split(separator: ".").first ?? "")]?["where"] as? String) != "云端" }
            if order.isEmpty, fallback == nil { return CallResult(ok: false, text: "", route: "direct", error: "这是私密任务，本机没有能「\(capability)」的") }
        }
        let report = { (o: CallResult, ms: Double) in
            // 没说是谁做的：按本机缓存的注册表取首选提供者补报，查不到写「没人能做」，不写 unknown
            var server = o.provider, tool = o.providerTool
            if server.isEmpty {
                if let k = order.first(where: { !$0.hasPrefix(me + ".") }), let dot = k.firstIndex(of: ".") {
                    server = String(k[..<dot]); tool = String(k[k.index(after: dot)...])
                } else { server = "没人能做：" + capability }
            }
            spool(["caller": me, "server": server, "tool": tool.isEmpty ? capability : tool,
                   "transport": "mcp", "args": args, "ok": o.ok, "ms": ms, "result": String(o.text.prefix(600)), "error": o.error])
        }
        if let fallback {
            var o = fallback(args); o.route = "direct"
            report(o, Date().timeIntervalSince(t0) * 1000)
            return o
        }
        let apps = reg["apps"] as? [String: [String: Any]] ?? [:]
        var out = CallResult(ok: false, text: "", route: "direct", error: "网关不通，也找不到能「\(capability)」的 App")
        for key in order {
            let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let t1 = Date()
            let cfg: [String: Any]? = (apps[parts[0]]?["command"] as? String).map { ["command": $0, "args": apps[parts[0]]?["args"] ?? []] }
            do {
                let r = try directMCP(parts[0], parts[1], args, timeout: timeout, config: cfg)
                out = CallResult(ok: (r["isError"] as? Bool) != true, text: firstText(r), result: r, route: "direct", transport: "mcp",
                                 provider: parts[0], providerTool: parts[1])
            } catch {
                out = CallResult(ok: false, text: "", route: "direct", transport: "mcp", error: error.localizedDescription, provider: parts[0], providerTool: parts[1])
            }
            report(out, Date().timeIntervalSince(t1) * 1000)
            if out.ok { break }
        }
        return out
    }

    /// 调别的 App 的命令行（~/.local/bin/<command>）
    static func callCLI(_ command: String, _ argv: [String], timeout: Double = 120) -> CallResult {
        let me = caller.isEmpty ? "unknown-app" : caller
        let t0 = Date()
        if gatewayUp() {
            let (o, netErr) = gatewayPost(["caller": me, "transport": "cli", "command": command, "argv": argv, "timeout": timeout], timeout: timeout + 30)
            if let o, o["exitCode"] != nil {
                return CallResult(ok: (o["ok"] as? Bool) ?? false, text: o["stdout"] as? String ?? "", route: "gateway", transport: "cli",
                                  jobId: o["jobId"] as? String ?? "", exitCode: Int32((o["exitCode"] as? Int) ?? -1),
                                  stderr: o["stderr"] as? String ?? "")
            }
            if o == nil && !netErr { return CallResult(ok: false, text: "", transport: "cli", error: "网关超时") }
        }
        launchGateway()
        let path = NSHomeDirectory() + "/.local/bin/" + command
        let r = runProcess(path, argv, timeout: timeout)
        let out = CallResult(ok: r.code == 0, text: r.out, route: "direct", transport: "cli", exitCode: r.code, stderr: r.err,
                             error: r.code == 0 ? "" : String(r.err.prefix(300)))
        // 补报时 server 先写命令名，网关按 ~/.local/bin 的归属换成 App 名
        spool(["caller": me, "server": cliOwner(command), "tool": ([command] + argv.prefix(1)).joined(separator: " "), "transport": "cli",
               "args": ["argv": argv], "ok": out.ok, "ms": Date().timeIntervalSince(t0) * 1000,
               "result": String(r.out.prefix(600)), "error": out.error])
        return out
    }

    // MARK: 内部

    static func firstText(_ r: [String: Any]) -> String {
        ((r["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    /// 返回（JSON, 是否网络错误）；网络错误 = 连不上 / 被断开，可以直连；超时不算
    static func gatewayPost(_ body: [String: Any], timeout: Double) -> ([String: Any]?, Bool) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(gatewayPort)/api/call")!, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        gatewayAuthorize(&req)
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var out: [String: Any]?
        nonisolated(unsafe) var netErr = false
        URLSession.shared.dataTask(with: req) { d, _, e in
            if let e = e as? URLError { netErr = e.code != .timedOut }
            if let d { out = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
            sem.signal()
        }.resume()
        sem.wait()
        return (out, netErr)
    }

    static func launchGateway() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-b", gatewayBundleID, "--args", "--background"]
        try? p.run()   // 不等：这次照样直连，下次就走网关了
    }

    static func spool(_ rec: [String: Any]) {
        var r = rec
        r["id"] = UUID().uuidString
        r["ts"] = Date().timeIntervalSince1970
        r["route"] = "direct"
        let me = (rec["caller"] as? String) ?? "unknown-app"
        try? FileManager.default.createDirectory(atPath: spoolDir, withIntermediateDirectories: true)
        guard let d = try? JSONSerialization.data(withJSONObject: r) else { return }
        let path = spoolDir + "/" + me + ".jsonl"
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(d + Data("\n".utf8)); try? h.close() }
    }

    /// 还没补报的直接调用（网关不通时队列组件显示用）
    static func pendingDirectCalls() -> [[String: Any]] {
        let me = caller.isEmpty ? "unknown-app" : caller
        guard let d = FileManager.default.contents(atPath: spoolDir + "/" + me + ".jsonl") else { return [] }
        return d.split(separator: UInt8(ascii: "\n")).compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
    }

    /// ~/.local/bin/<command> 指向哪个 App：按 ~/.claude.json 里同一个 .app 的 MCP 名
    static func cliOwner(_ command: String) -> String {
        let real = URL(fileURLWithPath: NSHomeDirectory() + "/.local/bin/" + command).resolvingSymlinksInPath().path
        guard let r = real.range(of: ".app/") else { return command }
        let bundle = String(real[..<r.lowerBound]) + ".app/"
        for (name, cfg) in mcpServersConfig() {
            if let c = cfg["command"] as? String, URL(fileURLWithPath: c).resolvingSymlinksInPath().path.hasPrefix(bundle) { return name }
        }
        return command
    }

    /// 有哪些 App、怎么启动：先读网关自己的清单 apps.json（网关没开也能读），再补上两份 Claude 配置里还有的
    static func mcpServersConfig() -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        if let d = FileManager.default.contents(atPath: NSHomeDirectory() + "/Library/Application Support/MCPGateway/apps.json"),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: [String: Any]] {
            for (k, v) in o where v["command"] is String || v["url"] is String {
                var x = v
                if x["args"] == nil, x["url"] == nil { x["args"] = ["--mcp"] }
                out[k] = x
            }
        }
        for p in [NSHomeDirectory() + "/.claude.json", NSHomeDirectory() + "/Library/Application Support/Claude/claude_desktop_config.json"] {
            guard let d = FileManager.default.contents(atPath: p),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
                  let s = o["mcpServers"] as? [String: [String: Any]] else { continue }
            for (k, v) in s where out[k] == nil { out[k] = v }
        }
        return out
    }

    struct DirectError: LocalizedError { let msg: String; var errorDescription: String? { msg } }

    /// 不经网关，按 Claude 配置里登记的命令启动对方的 MCP，调一次就关
    static func directMCP(_ server: String, _ tool: String, _ args: [String: Any], timeout: Double, config: [String: Any]? = nil) throws -> [String: Any] {
        guard let cfg = config ?? mcpServersConfig()[server] else { throw DirectError(msg: "网关不通，Claude 配置里也没有 \(server)") }
        if let url = cfg["url"] as? String { return try directHTTP(url, tool, args, timeout: timeout) }
        guard var cmd = cfg["command"] as? String else { throw DirectError(msg: "\(server) 没有启动命令") }
        if !cmd.hasPrefix("/") {
            for dir in [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] where FileManager.default.isExecutableFile(atPath: dir + "/" + cmd) { cmd = dir + "/" + cmd; break }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cmd)
        p.arguments = cfg["args"] as? [String] ?? []
        var env = ProcessInfo.processInfo.environment
        for (k, v) in cfg["env"] as? [String: String] ?? [:] { env[k] = v }
        p.environment = env
        let inp = Pipe(), outp = Pipe()
        p.standardInput = inp; p.standardOutput = outp; p.standardError = FileHandle.nullDevice
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        let send = { (o: [String: Any]) in
            if let d = try? JSONSerialization.data(withJSONObject: o) { inp.fileHandleForWriting.write(d + Data("\n".utf8)) }
        }
        let lines = LineReader(outp.fileHandleForReading)
        let deadline = Date().addingTimeInterval(timeout)
        let wait = { (id: Int) throws -> [String: Any] in
            while let line = lines.next(until: deadline) {
                if let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], (o["id"] as? Int) == id {
                    if let e = o["error"] as? [String: Any] { throw DirectError(msg: e["message"] as? String ?? "出错") }
                    return o["result"] as? [String: Any] ?? [:]
                }
            }
            throw DirectError(msg: "\(server) 没有回应（\(Int(timeout)) 秒）")
        }
        send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": caller.isEmpty ? "unknown-app" : caller, "version": "1"]]])
        _ = try wait(1)
        send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        send(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": tool, "arguments": args]])
        return try wait(2)
    }

    static func directHTTP(_ url: String, _ tool: String, _ args: [String: Any], timeout: Double) throws -> [String: Any] {
        nonisolated(unsafe) var session: String?
        let post = { (o: [String: Any]) -> [String: Any]? in
            var req = URLRequest(url: URL(string: url)!, timeoutInterval: timeout)
            req.httpMethod = "POST"
            req.httpBody = try? JSONSerialization.data(withJSONObject: o)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let session { req.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var out: [String: Any]?
            URLSession.shared.dataTask(with: req) { d, r, _ in
                if let h = r as? HTTPURLResponse, let s = h.value(forHTTPHeaderField: "Mcp-Session-Id") { session = s }
                let text = String(decoding: d ?? Data(), as: UTF8.self)
                let json = text.split(separator: "\n").first { $0.hasPrefix("data:") }.map { String($0.dropFirst(5)) } ?? text
                out = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
                sem.signal()
            }.resume()
            sem.wait()
            return out
        }
        _ = post(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": caller.isEmpty ? "unknown-app" : caller, "version": "1"]]])
        _ = post(["jsonrpc": "2.0", "method": "notifications/initialized"])
        guard let r = post(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": tool, "arguments": args]]) else {
            throw DirectError(msg: "连不上 \(url)")
        }
        if let e = r["error"] as? [String: Any] { throw DirectError(msg: e["message"] as? String ?? "出错") }
        return r["result"] as? [String: Any] ?? [:]
    }

    static func runProcess(_ path: String, _ argv: [String], timeout: Double) -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = argv
        let o = Pipe(), e = Pipe()
        p.standardOutput = o; p.standardError = e; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "", error.localizedDescription) }
        nonisolated(unsafe) var od = Data(), ed = Data()
        let g = DispatchGroup()
        g.enter(); DispatchQueue.global().async { od = o.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        g.enter(); DispatchQueue.global().async { ed = e.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        if g.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return (-2, "", "超时") }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: od, as: UTF8.self), String(decoding: ed, as: UTF8.self))
    }

    /// 按行读子进程输出，带截止时间
    final class LineReader {
        let h: FileHandle
        var buf = Data()
        var lines: [Data] = []
        let lock = NSCondition()
        var eof = false
        init(_ h: FileHandle) {
            self.h = h
            h.readabilityHandler = { [weak self] fh in
                guard let self else { return }
                let d = fh.availableData
                self.lock.lock()
                if d.isEmpty { self.eof = true; fh.readabilityHandler = nil }
                self.buf.append(d)
                while let i = self.buf.firstIndex(of: 10) {
                    self.lines.append(self.buf[self.buf.startIndex..<i]); self.buf = Data(self.buf[(i + 1)...])
                }
                self.lock.broadcast(); self.lock.unlock()
            }
        }
        func next(until: Date) -> Data? {
            lock.lock(); defer { lock.unlock() }
            while lines.isEmpty && !eof { if !lock.wait(until: until) { return nil } }
            return lines.isEmpty ? nil : lines.removeFirst()
        }
    }
}
