import SwiftUI
import WebRTC

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = Model()
    var window: NSWindow!
    func applicationDidFinishLaunching(_ notification: Notification) {
        RTCInitializeSSL()
        configureMenu()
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
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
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
    func windowWillClose(_ notification:Notification) { model.cancelReconnectAndExit(); model.host.stopListening() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {true}
    func applicationWillTerminate(_ notification: Notification) { model.cancelReconnectAndExit(); model.host.stopListening() }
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
        app.addItem(withTitle:"隐藏璐线",action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        app.addItem(withTitle:"退出璐线",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let edit = group("编辑")
        for (name,selector,key) in [("撤销","undo:","z"),("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle:name,action:NSSelectorFromString(selector),keyEquivalent:key)
        }
        let windowMenu = group("窗口")
        windowMenu.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        windowMenu.addItem(withTitle:"切换全屏",action:#selector(NSWindow.toggleFullScreen(_:)),keyEquivalent:"f")
            .keyEquivalentModifierMask = [.control,.command]
        windowMenu.addItem(withTitle:"关闭",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windowMenu
    }
}
if CommandLine.arguments.count == 2 {
    switch CommandLine.arguments[1] {
    case "--install-private-relay":
        exit(PrivateRelay.install(FileHandle.standardInput.readDataToEndOfFile()) ? 0 : 1)
    case "--check-private-relay":
        exit(PrivateRelay.read() == nil ? 1 : 0)
    default: break
    }
}
let application = NSApplication.shared
let delegate = App()
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
