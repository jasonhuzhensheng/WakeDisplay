// Copyright (c) 2026 Jason Hu (胡震生) — GPL-3.0-or-later. The WakeDisplay name and logo are not covered, see TRADEMARKS.md
import AppKit

/// 点图标在当前位置打开：复用已有窗口，跟到鼠标所在的屏幕和当前桌面（Space）。
/// 用法：启动时调 `ReopenHere.install()`；
/// `applicationShouldHandleReopen` 里 `return ReopenHere.handleReopen()`。
enum ReopenHere {
    private static var observer: NSObjectProtocol?
    /// 带 --background 启动的（MCP 调用时在后台拉起）
    static let launchedInBackground = CommandLine.arguments.contains("--background")
    private static var miniObserver: NSObjectProtocol?

    /// 启动时调用一次。之后每个主窗口都会在 App 被激活时跟到当前桌面，
    /// 而不是把人带去窗口原来所在的桌面。
    static func install() {
        guard observer == nil else { return }
        // 被 MCP / 网关在后台拉起时（open -g -j … --args --background）：藏起来，不显示窗口、不抢焦点
        if launchedInBackground { DispatchQueue.main.async { if !NSApp.isActive { NSApp.hide(nil) } } }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { note in
            if let w = note.object as? NSWindow { mark(w) }
        }
        // 最小化的窗口还原时（点图标或点 Dock 里的缩略图），也跟到鼠标所在的屏幕。
        // SwiftUI 在窗口全部最小化时会自己处理点图标，不经过 applicationShouldHandleReopen，所以在这里接。
        miniObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification, object: nil, queue: .main
        ) { note in
            if let w = note.object as? NSWindow, isMainWindow(w), let screen = mouseScreen() { follow(w, to: screen) }
        }
        NSApp.windows.forEach(mark)
    }

    /// `applicationShouldHandleReopen` 里直接 `return ReopenHere.handleReopen()`。
    /// App 已经在运行时，系统每次 `open` 它都会发一个「重新打开」事件，后台的 `open -g`（MCP、网关、
    /// 菜单栏管家查状态时拉起）也一样。只看这个事件就弹窗口，窗口会跳到鼠标当时所在的屏幕上。
    /// 这里分开两种：前台打开（访达双击、`open` 不带 -g、管家面板点一下）事件里带「要激活」标记 'aapd'；
    /// 点 Dock 图标时 App 已被激活。只有这两种才显示窗口，后台打开一律不弹。
    static func handleReopen() -> Bool {
        if userAskedReopen() { return !bring(userAsked: true) }
        // 激活有时晚一步到：稍后再看一次，真被激活了才显示
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if NSApp.isActive { bring(userAsked: true) } }
        return false
    }

    /// 这次「重新打开」是不是用户要打开（前台 open 带 'aapd'，或点 Dock 图标时 App 已被激活）。
    /// 自己写 applicationShouldHandleReopen 的 App，开头先 `guard ReopenHere.userAskedReopen() else { return ReopenHere.handleReopen() }`。
    static func userAskedReopen() -> Bool {
        let aapd = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(0x6161_7064))?.booleanValue ?? false   // 'aapd'
        return aapd || NSApp.isActive
    }

    /// 把已有窗口带到当前屏幕和当前桌面并置前。没有可用窗口时返回 false，交给系统默认处理（新开窗口）。
    /// userAsked：确定是用户要打开（前台 open / 点图标），后台拉起的也要显示
    @discardableResult
    static func bring(userAsked: Bool = false) -> Bool {
        // 后台拉起、Jason 还没点过图标（App 没被激活）：启动时这次 bring 不显示窗口
        if launchedInBackground && !NSApp.isActive && !userAsked { return true }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        let all = NSApp.windows.filter(isMainWindow)
        var targets = all.filter { $0.isVisible || $0.isMiniaturized }
        // 窗口都被关掉了：重新显示一个，不新开第二个。
        if targets.isEmpty, let closed = all.first(where: { !isSettings($0) }) { targets = [closed] }
        guard !targets.isEmpty else { return false }

        let screen = mouseScreen()
        for w in targets {
            mark(w)
            if w.isMiniaturized { w.deminiaturize(nil) } else if let screen { follow(w, to: screen) }
        }
        let front = targets.first(where: { $0.isMainWindow }) ?? targets[0]
        for w in targets where w !== front { w.orderFront(nil) }
        front.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    /// 窗口不在目标屏幕上就挪过去。
    private static func follow(_ w: NSWindow, to screen: NSScreen) {
        guard w.screen != screen, !w.styleMask.contains(.fullScreen) else { return }
        move(w, to: screen)
        // 系统恢复窗口位置有时会晚一步把它放回原处，过一会儿再确认几次。
        for delay in [0.25, 0.7, 1.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if w.isVisible, !w.isMiniaturized, w.screen != screen { move(w, to: screen) }
            }
        }
    }

    private static func isMainWindow(_ w: NSWindow) -> Bool {
        // 关掉的窗口 canBecomeMain 会变成 false（纯 AppKit 实测），隐藏时不看这一项
        (w.canBecomeMain || !w.isVisible) && !(w is NSPanel) && w.styleMask.contains(.titled)
    }

    private static func isSettings(_ w: NSWindow) -> Bool {
        (w.identifier?.rawValue ?? "").localizedCaseInsensitiveContains("settings")
    }

    private static func mark(_ w: NSWindow) {
        guard isMainWindow(w), !w.styleMask.contains(.fullScreen),
              !w.collectionBehavior.contains(.canJoinAllSpaces) else { return }
        w.collectionBehavior.insert(.moveToActiveSpace)
    }

    private static func mouseScreen() -> NSScreen? {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main
    }

    /// 挪到目标屏幕：尺寸不超过可见区域，保持在原屏幕上的相对位置。
    private static func move(_ w: NSWindow, to screen: NSScreen) {
        let area = screen.visibleFrame
        var f = w.frame
        f.size.width = min(f.width, area.width)
        f.size.height = min(f.height, area.height)
        if let old = w.screen?.visibleFrame, old.width > f.width, old.height > f.height {
            let rx = (w.frame.minX - old.minX) / (old.width - w.frame.width)
            let ry = (w.frame.minY - old.minY) / (old.height - w.frame.height)
            f.origin.x = area.minX + max(0, min(1, rx)) * (area.width - f.width)
            f.origin.y = area.minY + max(0, min(1, ry)) * (area.height - f.height)
        } else {
            f.origin.x = area.midX - f.width / 2
            f.origin.y = area.midY - f.height / 2
        }
        w.setFrame(f, display: true)
    }
}
