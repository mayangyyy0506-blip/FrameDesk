import ServiceManagement
import SwiftUI
import WebRTC

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = Model()
    var window: NSWindow!
    var statusItem: NSStatusItem!
    var autoStartMenuItem: NSMenuItem?
    var idleActivityToken: NSObjectProtocol?
    var isQuitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Strict single-instance guard: prevent two LuXian copies (e.g. /Applications vs dist/)
        // from fighting over port 47988 and the same MQTT WAN signaling room!
        if let bundleID = Bundle.main.bundleIdentifier {
            let me = ProcessInfo.processInfo.processIdentifier
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0.processIdentifier != me }
            if let existing = others.first {
                existing.activate(options: [.activateAllWindows])
                NSApp.terminate(nil)
                return
            }
        }
        RTCInitializeSSL()
        // Prevent macOS App Nap from throttling/suspending the idle TLS listener & MQTT keepalive
        // so incoming phone/computer connections always succeed on the first tap without focusing the window!
        idleActivityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Keep LuXian resident and immediately reachable for remote connections"
        )
        configureMenu()
        configureStatusItem()
        let size = NSSize(width:960,height:680)
        window = DeskWindow(contentRect:NSRect(origin:.zero,size:size),
            styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],
            backing:.buffered,defer:false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.title = "璐线"
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width:900,height:636)
        let root = NSHostingView(rootView:DeskRoot(model:model))
        root.sizingOptions = []
        window.contentView = root
        window.setContentSize(size)
        window.center()
        let launchedHidden = CommandLine.arguments.contains("--minimized")
        if !launchedHidden {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps:true)
        }
        #if SCREEN_CHECK
        let dir = URL(fileURLWithPath:CommandLine.arguments[1])
        for (n,page) in Page.allCases.enumerated(){
            DispatchQueue.main.asyncAfter(deadline:.now()+0.45*Double(2*n+1)){self.model.page=page}
            DispatchQueue.main.asyncAfter(deadline:.now()+0.45*Double(2*n+2)){
                let rep = root.bitmapImageRepForCachingDisplay(in:root.bounds)!
                root.cacheDisplay(in:root.bounds,to:rep)
                try! rep.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent("screen\(n).png"))
                if n==Page.allCases.count-1 {NSApp.terminate(nil)}
            }
        }
        #endif
    }

    // Keep resident in menu bar when clicking the red close (X) button or minimizing!
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isQuitting {
            return true
        }
        sender.orderOut(nil)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        if let token = idleActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            idleActivityToken = nil
        }
        model.cancelReconnectAndExit()
        model.host.stopListening()
    }

    @objc private func showMainWindow() {
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggleAutoStart() {
        let current = isAutoStartEnabled()
        do {
            if current {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            // Keep UI state honest if macOS blocks registration or requires approval in System Settings.
        }
        syncAutoStartMenuItem()
    }

    @objc private func quitApp() {
        isQuitting = true
        NSApp.terminate(nil)
    }

    private func isAutoStartEnabled() -> Bool {
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }

    private func syncAutoStartMenuItem() {
        autoStartMenuItem?.state = isAutoStartEnabled() ? .on : .off
    }

    private func configureStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            let sym = NSImage(systemSymbolName: "rectangle.connected.to.line.below", accessibilityDescription: "璐线")
                ?? NSImage(systemSymbolName: "display", accessibilityDescription: "璐线")
            sym?.isTemplate = true
            btn.image = sym
            btn.toolTip = "璐线远程（常驻待命中）"
        }
        let menu = NSMenu()
        let titleItem = NSMenuItem(title: "璐线远程（常驻待命中）", action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(.separator())

        let showItem = NSMenuItem(title: "显示璐线主窗口", action: #selector(showMainWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let autoItem = NSMenuItem(title: "开机启动", action: #selector(toggleAutoStart), keyEquivalent: "")
        autoItem.target = self
        autoStartMenuItem = autoItem
        menu.addItem(autoItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出璐线", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.delegate = self
        statusItem.menu = menu
        syncAutoStartMenuItem()
    }

    private func configureMenu() {
        let menu = NSMenu()
        func group(_ name:String)->NSMenu{
            let root = menu.addItem(withTitle:name,action:nil,keyEquivalent:"")
            let sub=NSMenu(title:name)
            root.submenu=sub
            return sub
        }
        let app = group("璐线")
        app.addItem(withTitle:"关于璐线",action:#selector(NSApplication.orderFrontStandardAboutPanel(_:)),keyEquivalent:"")
        app.addItem(.separator())
        app.addItem(withTitle:"显示主窗口",action:#selector(showMainWindow),keyEquivalent:"")
        app.addItem(withTitle:"隐藏璐线",action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        let quitMenuItem = app.addItem(withTitle:"退出璐线",action:#selector(quitApp),keyEquivalent:"q")
        quitMenuItem.target = self
        let edit = group("编辑")
        for (name,selector,key) in [("撤销","undo:","z"),("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle:name,action:NSSelectorFromString(selector),keyEquivalent:key)
        }
        let windowMenu = group("窗口")
        windowMenu.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        windowMenu.addItem(withTitle:"切换全屏",action:#selector(NSWindow.toggleFullScreen(_:)),keyEquivalent:"f")
            .keyEquivalentModifierMask = [.control,.command]
        windowMenu.addItem(withTitle:"关闭（常驻菜单栏）",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windowMenu
    }
}

extension App: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        syncAutoStartMenuItem()
    }
}

let application = NSApplication.shared
let delegate = App()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
