// Copyright (c) 2026 Jason Hu (胡震生) — GPL-3.0-or-later. The WakeDisplay name and logo are not covered, see TRADEMARKS.md
// Product extras: What's New after an update, Report an Issue, crash reporting, sponsorship.
// 产品化功能：更新后的「新功能」窗口、反馈问题、崩溃上报、赞助入口。
import Cocoa

private let ud = UserDefaults.standard
/// 显示给用户看的名字：取 Info.plist 的显示名（本机安装版是「AI唤醒屏幕」，公开发布版是 WakeDisplay）
let appName = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "WakeDisplay"
func named(_ s: String) -> String { s.replacingOccurrences(of: "WakeDisplay", with: appName) }
let repoURL = "https://github.com/jasonhuzhensheng/WakeDisplay"

// MARK: - Sponsorship (fill in to show; empty entries are hidden from the menu)

enum Sponsor {
    static let githubSponsors = "https://github.com/sponsors/jasonhuzhensheng"
    /// (label, address). Leave the address empty to hide that coin.
    static let crypto: [(String, String)] = [
        ("BTC", ""),
        ("ETH / USDT (ERC-20)", ""),
        ("SOL", ""),
    ]
    static var cryptoVisible: [(String, String)] { crypto.filter { !$0.1.isEmpty } }
}

// MARK: - What's New (shown once after the version changes)

enum WhatsNew {
    /// (Not called at launch any more — What's New is only shown from About ▸ Updates ▸ What's New…)
    static func showIfUpdated() {
        let cur = Updater.currentVersion
        let last = ud.string(forKey: "lastRunVersion")
        ud.set(cur, forKey: "lastRunVersion")
        guard let last, last != cur, Updater.isNewer(cur, than: last) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { show(cur) }
    }

    /// Fetch the GitHub release notes for a version and show the "What's new" section
    static func show(_ version: String = Updater.currentVersion) {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/jasonhuzhensheng/WakeDisplay/releases/tags/v\(version)")!)
        req.setValue("WakeDisplay/\(version)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15
        net.dataTask(with: req) { data, _, _ in
            var notes = ""
            if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let body = json["body"] as? String {
                notes = extract(body)
            }
            DispatchQueue.main.async {
                let a = NSAlert()
                a.messageText = L("What's New in ") + "\(appName) v\(version)"
                a.informativeText = notes.isEmpty ? repoURL + "/releases" : notes
                a.addButton(withTitle: L("Close"))
                a.addButton(withTitle: L("Open GitHub"))
                NSApp.activate(ignoringOtherApps: true)
                if a.runModal() == .alertSecondButtonReturn { openURL(repoURL + "/releases/tag/v\(version)") }
            }
        }.resume()
    }

    /// Take the "## What's new" section of the release body and make it plain text
    static func extract(_ body: String) -> String {
        let lines = body.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.lowercased().hasPrefix("## what's new") }) else { return "" }
        var out: [String] = []
        for l in lines[(start + 1)...] {
            if l.hasPrefix("## ") { break }
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            out.append(t.hasPrefix("- ") ? "• " + String(t.dropFirst(2)) : t)
        }
        return out.prefix(20).joined(separator: "\n")
    }
}

// MARK: - Report an Issue (GitHub issue pre-filled with system + display info)

enum Feedback {
    static func systemInfo() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var lines = [
            "- WakeDisplay: v\(Updater.currentVersion)",
            "- macOS: \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            "- Chip: \(Telemetry.architecture)",
            "- Language: \(effectiveLang().rawValue)",
        ]
        for d in physicalExternals() {
            let m = CGDisplayCopyDisplayMode(d)
            let res = m.map { "\($0.width)×\($0.height) (\($0.pixelWidth)×\($0.pixelHeight) px) @ \(Int($0.refreshRate.rounded()))Hz" } ?? "?"
            lines.append("- Display: \(displayName(d)) — \(res)")
        }
        return lines.joined(separator: "\n")
    }

    static func openIssue() {
        let body = """
        **What happened? / 发生了什么？**


        **Steps to reproduce / 复现步骤**
        1.

        **System / 系统信息**
        \(systemInfo())
        """
        var c = URLComponents(string: repoURL + "/issues/new")!
        c.queryItems = [URLQueryItem(name: "body", value: body)]
        if let u = c.url { openURL(u.absoluteString) }
        Telemetry.feature("reportIssue")
    }
}

// MARK: - Crash reporting (anonymous, via TelemetryDeck)
//
// A "running" flag is set at launch and cleared on a clean quit. If it is still set at the next
// launch, the previous run ended abnormally (crash or force quit) → one App.abnormalExit signal.
// Uncaught Objective-C exceptions also record their name/reason for that signal.

enum CrashReporter {
    static var enabled: Bool {
        get { ud.object(forKey: "crashReports") as? Bool ?? true }
        set { ud.set(newValue, forKey: "crashReports") }
    }

    static func start() {
        if ud.bool(forKey: "runningFlag") {
            let reason = ud.string(forKey: "lastExceptionReason") ?? "unknown"
            let ver = ud.string(forKey: "runningVersion") ?? "?"
            if enabled {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {   // keep launch free of network work
                    Telemetry.sendAlways("App.abnormalExit", ["Crash.version": ver, "Crash.reason": String(reason.prefix(200))])
                }
            }
        }
        ud.removeObject(forKey: "lastExceptionReason")
        ud.set(true, forKey: "runningFlag")
        ud.set(Updater.currentVersion, forKey: "runningVersion")
        NSSetUncaughtExceptionHandler { e in
            UserDefaults.standard.set("\(e.name.rawValue): \(e.reason ?? "")", forKey: "lastExceptionReason")
            UserDefaults.standard.synchronize()
        }
    }

    static func cleanExit() { ud.set(false, forKey: "runningFlag") }
}

// MARK: - Menus

final class ExtrasMenu: NSObject {
    static let shared = ExtrasMenu()

    private func it(_ title: String, _ sel: Selector?, on: Bool = false, obj: Any? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self
        i.state = on ? .on : .off; i.representedObject = obj
        return i
    }
    private func sub(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let s = NSMenu(); items.forEach { s.addItem($0) }
        let p = NSMenuItem(title: title, action: nil, keyEquivalent: ""); p.submenu = s
        return p
    }

    /// About ▸ Sponsor ▸ (Crypto ▸)
    func sponsorMenu() -> NSMenuItem {
        var items = [it("GitHub Sponsors", #selector(openSponsors))]
        let coins = Sponsor.cryptoVisible
        if !coins.isEmpty {
            items.append(sub(L("Crypto"), coins.map { it($0.0 + "  " + short($0.1), #selector(copyAddress(_:)), obj: $0) }))
        }
        return sub("❤️ " + L("Sponsor"), items)
    }

    /// About ▸ Privacy ▸
    func privacyMenu() -> NSMenuItem {
        sub("🔒 " + L("Privacy"), [
            it(L("Send Anonymous Usage Stats"), #selector(toggleStats), on: Telemetry.enabled),
            it(L("Send Crash Reports"), #selector(toggleCrash), on: CrashReporter.enabled),
        ])
    }

    func whatsNewItem() -> NSMenuItem { it(L("What's New…"), #selector(whatsNew)) }
    func reportIssueItem() -> NSMenuItem { it(L("Report an Issue…"), #selector(reportIssue)) }

    private func short(_ a: String) -> String { a.count > 14 ? "\(a.prefix(6))…\(a.suffix(6))" : a }

    @objc func openSponsors() { openURL(Sponsor.githubSponsors); Telemetry.feature("sponsor") }
    @objc func copyAddress(_ s: NSMenuItem) {
        guard let pair = s.representedObject as? (String, String) else { return }
        let (coin, addr) = pair
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(addr, forType: .string)
        let a = NSAlert(); a.messageText = L("Address copied to clipboard."); a.informativeText = "\(coin)\n\(addr)"
        NSApp.activate(ignoringOtherApps: true); a.runModal()
        Telemetry.feature("sponsorCrypto")
    }
    @objc func toggleStats() { Telemetry.enabled.toggle() }
    @objc func toggleCrash() { CrashReporter.enabled.toggle() }
    @objc func whatsNew() { WhatsNew.show() }
    @objc func reportIssue() { Feedback.openIssue() }
}

// MARK: - Outdoor Mode reminder after the lid opens / screen wakes / unlock
//
// Outdoor Mode drains the battery, so if it is still on when the user comes back, flash a small
// HUD for about a second: "☀️ Outdoor Mode is on · Press ⌃⌥⌘B to turn it off".
// 合盖再打开（屏幕唤醒或解锁后），如果户外模式仍开着，屏幕中央提示约 1 秒后自动消失。

enum WakeReminder {
    private static var lastShown = Date.distantPast
    private static var hud: NSWindow?

    static func start() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in trigger() }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in trigger() }
        // With a password, the first HUD is hidden behind the lock screen → show again after unlock
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                                                            object: nil, queue: .main) { _ in trigger() }
    }

    private static func trigger() {
        guard outdoor.isOn else { return }
        outdoor.refresh()                                   // sleep resets backlight + gamma; re-apply now
        guard Date().timeIntervalSince(lastShown) > 2 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {   // let the screen finish lighting up
            guard outdoor.isOn else { return }
            lastShown = Date()
            show("☀️ " + L("Outdoor Mode is on"), L("Press ⌃⌥⌘B to turn it off"))
        }
    }

    /// Small centered HUD on the built-in display; fades out after ~1 s, never takes focus or clicks
    static func show(_ title: String, _ subtitle: String) {
        hud?.orderOut(nil)
        let screen = builtinDisplay().flatMap(screenFor) ?? NSScreen.main ?? NSScreen.screens.first!
        let size = NSSize(width: 460, height: 104)
        let f = screen.frame
        let rect = NSRect(x: f.midX - size.width / 2, y: f.midY - size.height / 2, width: size.width, height: size.height)

        let w = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        w.level = .screenSaver
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let fx = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 18
        fx.layer?.masksToBounds = true

        let t = NSTextField(labelWithString: title)
        t.font = .systemFont(ofSize: 22, weight: .semibold)
        t.alignment = .center
        t.frame = NSRect(x: 16, y: 52, width: size.width - 32, height: 30)
        let s = NSTextField(labelWithString: subtitle)
        s.font = .systemFont(ofSize: 15)
        s.textColor = .secondaryLabelColor
        s.alignment = .center
        s.frame = NSRect(x: 16, y: 22, width: size.width - 32, height: 22)
        fx.addSubview(t); fx.addSubview(s)

        w.contentView = fx
        w.alphaValue = 0
        w.orderFrontRegardless()
        hud = w
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; w.animator().alphaValue = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15) {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; w.animator().alphaValue = 0 },
                                                 completionHandler: { w.orderOut(nil); if hud === w { hud = nil } })
        }
    }
}

// MARK: - Share with friends (system share sheet + Post on X + Copy Link)
// 一键分享：系统分享面板（信息 / 邮件 / AirDrop …）+ 发到 X + 复制链接

final class ShareController: NSObject, NSSharingServicePickerDelegate {
    static let shared = ShareController()

    static var text: String {
        L("WakeDisplay: a free macOS menu-bar app that wakes dark external displays, unlocks sharp HiDPI scaling and makes your MacBook readable in the sun.")
    }
    static var url: URL { URL(string: repoURL)! }

    /// Show the share sheet anchored to the menu-bar icon (or the mouse if the icon is hidden)
    func show(from button: NSView?) {
        let picker = NSSharingServicePicker(items: [ShareController.text, ShareController.url])
        picker.delegate = self
        NSApp.activate(ignoringOtherApps: true)
        if let b = button, b.window != nil {
            picker.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        } else {
            // Fallback: tiny transparent window at the mouse to anchor the picker
            let p = NSEvent.mouseLocation
            let w = NSWindow(contentRect: NSRect(x: p.x, y: p.y, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false; w.backgroundColor = .clear; w.level = .popUpMenu
            w.orderFrontRegardless()
            picker.show(relativeTo: .zero, of: w.contentView!, preferredEdge: .minY)
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { w.orderOut(nil) }
        }
        Telemetry.feature("shareOpened")
    }

    // Add "Post on X" and "Copy Link" to the system services
    func sharingServicePicker(_ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
                              proposedSharingServices proposed: [NSSharingService]) -> [NSSharingService] {
        let icon = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil) ?? NSImage()
        let x = NSSharingService(title: L("Post on X"), image: NSImage(systemSymbolName: "bubble.left", accessibilityDescription: nil) ?? icon,
                                 alternateImage: nil) {
            var c = URLComponents(string: "https://x.com/intent/post")!
            c.queryItems = [URLQueryItem(name: "text", value: ShareController.text + " @HUZHENSHENG"),
                            URLQueryItem(name: "url", value: repoURL)]
            if let u = c.url { openURL(u.absoluteString) }
            Telemetry.feature("share", source: "x")
        }
        let copy = NSSharingService(title: L("Copy Link"), image: NSImage(systemSymbolName: "link", accessibilityDescription: nil) ?? icon,
                                    alternateImage: nil) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ShareController.text + "\n" + repoURL, forType: .string)
            WakeReminder.show("🔗 " + L("Link copied"), repoURL.replacingOccurrences(of: "https://", with: ""))
            Telemetry.feature("share", source: "copy")
        }
        return [x, copy] + proposed
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        if let s = service, s.title != L("Post on X"), s.title != L("Copy Link") {
            Telemetry.feature("share", source: "system")
        }
    }
}

// MARK: - Background errors: log (all builds); local install also reports to the AI gateway
//
// Background work (per-display restore, sharp scaling, outdoor mode, display modes, light sensor)
// has no UI to show a failure in, so it is written to the system log (Console / `log show`).
// The public build stops there. Jason's local build (build.sh without SKIP_INSTALL adds
// -D LOCAL_GATEWAY) also posts it to the local AI gateway's error queue; that code is not compiled
// into public builds at all.
// 后台出错：所有版本写系统日志；只有本机安装版（-D LOCAL_GATEWAY）另报 AI网关 统一错误队列。

private let lastBackgroundError = NSMutableDictionary()   // ObjC dictionary: no generic code added to the binary

/// `kind`: what kind of work failed (no IDs / names in it); `context`: details for whoever fixes it
func backgroundError(_ kind: String, _ message: String, code: Int32? = nil, transient: Bool = false, context: String = "") {
    let error = code.map { message + " " + String($0) } ?? message
    let key = kind + "|" + error, now = Date.timeIntervalSinceReferenceDate
    if let t = lastBackgroundError[key] as? Double, now - t < 600 { return }   // timers repeat: once per 10 min
    lastBackgroundError[key] = now
    NSLog("WakeDisplay background error [%@]: %@ — %@", kind, error, context)
    #if LOCAL_GATEWAY
    GatewayErrors.report(kind: kind, error: error, transient: transient, context: context)
    #endif
}

#if LOCAL_GATEWAY
enum GatewayErrors {
    static func report(kind: String, error: String, transient: Bool, context: String) {
        let ver = Updater.currentVersion
        var body: [String: Any] = ["app": "wakedisplay", "kind": kind, "error": String(error.prefix(2000)), "transient": transient,
                                   "context": String((context + "\n版本 \(ver)；日志：log show --last 1h --predicate 'process == \"\(appName)\"' | grep 'background error'").suffix(4000))]
        // Source repo, for the auto-fix. build.sh passes relative file names, so #filePath is relative: fall back to the usual checkout
        // Don't probe the disk: the checkout lives in ~/Downloads, which macOS guards with a permission prompt.
        // Derive it from the path only (Jason 2026-12-20: apps only touch their own folders).
        let file = #filePath
        body["repo"] = file.hasPrefix("/") ? URL(fileURLWithPath: file).deletingLastPathComponent().path
                                           : NSHomeDirectory() + "/Downloads/WakeDisplay"
        var req = URLRequest(url: URL(string: "http://127.0.0.1:47840/api/errors")!, timeoutInterval: 3)
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        McpKit.gatewayAuthorize(&req)
        URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()   // gateway not running → drop it; the error will recur
    }
}
#endif
