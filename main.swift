import AppKit
import CoreGraphics
import ServiceManagement
import OSLog
import SwiftUI

private let log = Logger(subsystem: "local.sidecar.main", category: "connection")

private func displays() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}

private func airPlayDisplays() -> [CGDirectDisplayID] {
    // Sidecar currently uses this vendor value, also shared by other AirPlay displays.
    displays().filter { CGDisplayVendorNumber($0) == 0x6161706C }
}

private func makeMain(_ target: CGDirectDisplayID, mirrorExternal: Bool = false) -> Bool {
    let previous = CGMainDisplayID()
    let external = displays().filter {
        $0 != target && CGDisplayIsBuiltin($0) == 0 &&
        ![UInt32(0x6161706C), 0x5449, 0x756e6b6e].contains(CGDisplayVendorNumber($0))
    }
    let mirrorsReady = !mirrorExternal || external.allSatisfy { CGDisplayMirrorsDisplay($0) == target }
    if target == previous && CGDisplayMirrorsDisplay(target) == kCGNullDirectDisplay && mirrorsReady { return true }
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }

    // Move a mirror source only after releasing its mirror followers.
    if previous != target {
        for id in displays() where CGDisplayMirrorsDisplay(id) == target {
            guard CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
    }
    if CGDisplayMirrorsDisplay(target) != kCGNullDirectDisplay,
       CGConfigureDisplayMirrorOfDisplay(config, target, kCGNullDirectDisplay) != .success {
        CGCancelDisplayConfiguration(config)
        return false
    }
    // Move the old main to the right of the iPad when it is an independent display.
    if previous != target, previous != kCGNullDirectDisplay, CGDisplayIsInMirrorSet(previous) == 0,
       CGConfigureDisplayOrigin(config, previous, Int32(CGDisplayBounds(target).width), 0) != .success {
        CGCancelDisplayConfiguration(config)
        return false
    }
    if mirrorExternal && previous == target {
        for id in external {
            guard CGConfigureDisplayMirrorOfDisplay(config, id, target) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
    }
    guard CGConfigureDisplayOrigin(config, target, 0, 0) == .success else {
        CGCancelDisplayConfiguration(config)
        return false
    }
    return CGCompleteDisplayConfiguration(config, .forSession) == .success
}

private func mirror(_ display: CGDirectDisplayID, to target: CGDirectDisplayID) -> Bool {
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
    guard CGConfigureDisplayMirrorOfDisplay(config, display, target) == .success else {
        CGCancelDisplayConfiguration(config)
        return false
    }
    return CGCompleteDisplayConfiguration(config, .forSession) == .success
}

private func extendDisplay(_ target: CGDirectDisplayID, beside base: CGDirectDisplayID) -> Bool {
    if CGMainDisplayID() == base,
       CGDisplayMirrorsDisplay(target) == kCGNullDirectDisplay,
       CGDisplayMirrorsDisplay(base) == kCGNullDirectDisplay,
       CGDisplayBounds(target).minX == CGDisplayBounds(base).width,
       CGDisplayBounds(target).minY == 0 { return true }
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
    for id in [target, base] where CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay {
        guard CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
    }
    guard CGConfigureDisplayOrigin(config, base, 0, 0) == .success,
          CGConfigureDisplayOrigin(config, target, Int32(CGDisplayBounds(base).width), 0) == .success else {
        CGCancelDisplayConfiguration(config)
        return false
    }
    return CGCompleteDisplayConfiguration(config, .forSession) == .success
}

final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private var manager: Any?
    private var item: NSStatusItem!
    private var timer: Timer?
    private let exclusiveDisplay = ExclusiveDisplay()
    private lazy var quickConnect = QuickConnect { [weak self] in
        guard let self else { return (503, "MacToPad 尚未准备好") }
        guard self.selected != nil else { return (409, "请先在 MacToPad 菜单选择 iPad") }
        guard self.pending == nil else { return (202, "正在连接，请稍候") }
        DispatchQueue.main.async { [weak self] in self?.useMainDisplay() }
        return (202, "已收到连接请求，正在将 iPad 设为主显示器")
    }

    private var guideWindow: NSWindow?
    private let guideModel = ConnectionGuideModel()
    private var pending: UUID?
    private var temporaryDisplay: Any?
    private var targetDisplay: CGDirectDisplayID?
    private var retryAfter = Date.distantPast
    private var attempts = 0
    private var disconnectedSince: Date?
    private var connectedSince: Date?
    private var wakeReadyAt = Date.distantPast
    private var paused = false
    private var sleeping = false
    private var message = "正在搜索 iPad…"

    private var selected: String? { defaults.string(forKey: "device") }
    private var automatic: Bool { defaults.object(forKey: "automatic") as? Bool ?? true }
    private var extended: Bool { defaults.bool(forKey: "ipadExtended") }
    private var externalExtended: Bool { !extended && defaults.bool(forKey: "externalExtended") }
    private var wired: Bool { defaults.bool(forKey: "wired") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        manager = SidecarBridge.manager()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "ipad.landscape", accessibilityDescription: "MacToPad")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        if let index = CommandLine.arguments.firstIndex(of: "--setup"),
           CommandLine.arguments.indices.contains(index + 1) {
            defaults.set(CommandLine.arguments[index + 1], forKey: "device")
            defaults.set(true, forKey: "automatic")
            if CommandLine.arguments.contains("--usb") { defaults.set(true, forKey: "wired") }
            if CommandLine.arguments.contains("--login"), SMAppService.mainApp.status != .enabled, SMAppService.mainApp.status != .requiresApproval {
                toggleLogin()
            }
        }
        if defaults.bool(forKey: "quickConnectEnabled") { quickConnect.start() }
        if CommandLine.arguments.contains("--main-external") { useMainWithExternal() }
        else if CommandLine.arguments.contains("--extended") { useExtendedDisplay() }
        else if CommandLine.arguments.contains("--connect") { useMainDisplay() }
        else { tick() }
        if (selected == nil && !defaults.bool(forKey: "openedConnectionGuide"))
            || CommandLine.arguments.contains("--guide") {
            showGuide()
        }
    }

    @objc private func showGuide() {
        if guideWindow?.isVisible == true {
            guideWindow?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        defaults.set(true, forKey: "openedConnectionGuide")
        guideModel.connect = { [weak self] name, wired in
            guard let self, self.pending == nil else { return }
            self.defaults.set(wired, forKey: "wired")
            self.defaults.set(name, forKey: "device")
            self.connectNow()
        }
        guideModel.step = 0
        guideModel.wired = wired
        guideModel.selection = selected ?? ""
        let guide = ConnectionGuide(model: guideModel) { [weak self] in
            self?.guideWindow?.close()
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: guide))
        window.title = "MacToPad"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 500, height: 465))
        window.isReleasedWhenClosed = false
        guideWindow = window
        if let screen = NSScreen.screens.first {
            let bounds = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: bounds.midX - window.frame.width / 2,
                                          y: bounds.midY - window.frame.height / 2))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        updateGuide()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func updateGuide() {
        guard guideWindow?.isVisible == true else { return }
        let names = (devices(connected: false) ?? []).compactMap { SidecarBridge.name($0) }
        let unique = Dictionary(grouping: names, by: { $0 }).filter { $0.value.count == 1 }.keys.sorted()
        if guideModel.devices != unique { guideModel.devices = unique }
        if !unique.contains(guideModel.selection) {
            let choice = unique.count == 1 ? unique[0] : ""
            if guideModel.selection != choice { guideModel.selection = choice }
        }
        if guideModel.busy != (pending != nil) { guideModel.busy = pending != nil }
        if guideModel.status != message { guideModel.status = message }
    }

    @objc private func sleep(_ notification: Notification) {
        exclusiveDisplay.restore()
        sleeping = true
        connectedSince = nil
    }

    @objc private func wake(_ notification: Notification) {
        sleeping = false
        wakeReadyAt = Date().addingTimeInterval(6)
        resetReconnectAttempts()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.tick() }
    }

    private func resetReconnectAttempts() {
        attempts = 0
        retryAfter = .distantPast
        disconnectedSince = nil
    }

    private func waitForDevice() {
        if disconnectedSince == nil { disconnectedSince = Date() }
        report("等待 iPad 可连接…")
    }

    private func isReachable(_ device: Any) -> Bool {
        // Sidecar's private status has empirical wireless and cable bits.
        // An unavailable status falls back to the bounded attempt policy.
        guard let status = SidecarBridge.status(device)?.uint64Value else { return true }
        let wireless: UInt64 = 1 << 9
        let cable: UInt64 = (1 << 2) | (1 << 24)
        return status & cable == cable || (!wired && status & wireless != 0)
    }

    private func devices(connected: Bool) -> [Any]? {
        guard let manager else { return nil }
        return SidecarBridge.devices(manager, connected: connected)
    }

    private func matching(_ list: [Any], _ name: String) -> [Any] {
        list.filter { SidecarBridge.name($0) == name }
    }

    private func report(_ text: String) {
        defer { updateGuide() }
        guard message != text else { return }
        message = text
        item.button?.toolTip = text
        log.info("\(text, privacy: .public)")
    }

    private func tick(manual: Bool = false) {
        defer { updateGuide() }
        if extended || externalExtended || airPlayDisplays().isEmpty ||
            targetDisplay.map({ !airPlayDisplays().contains($0) }) == true {
            exclusiveDisplay.restore()
        }
        guard pending == nil, !sleeping else { return }
        guard let available = devices(connected: false), let connected = devices(connected: true) else {
            report("当前系统的随行接口不可用")
            return
        }

        guard let selected else {
            report(available.isEmpty ? "未发现 iPad" : "请在菜单中选择 iPad")
            return
        }
        if matching(connected, selected).count == 1 {
            guard manual || !paused else { return }
            disconnectedSince = nil
            if !airPlayDisplays().isEmpty {
                if connectedSince == nil { connectedSince = Date() }
                if let connectedSince, Date().timeIntervalSince(connectedSince) >= 20 {
                    attempts = 0
                }
            } else {
                connectedSince = nil
            }
            guard Date() >= retryAfter || manual else { return }
            promote()
            return
        }
        connectedSince = nil
        targetDisplay = nil
        guard manual || (automatic && !paused) else { return }
        guard connected.isEmpty else {
            report("另一台设备正在使用随行")
            return
        }
        let candidates = matching(available, selected)
        if candidates.isEmpty {
            waitForDevice()
            return
        }
        guard candidates.count == 1 else {
            report("有同名 iPad，请先重命名")
            return
        }
        if !manual {
            guard Date() >= wakeReadyAt else { return }
            guard isReachable(candidates[0]) else {
                waitForDevice()
                return
            }
            if let disconnectedSince, Date().timeIntervalSince(disconnectedSince) >= 30 {
                resetReconnectAttempts()
            }
            disconnectedSince = nil
            guard attempts < 3 else {
                report("自动重连暂歇，可手动连接或等待 iPad 重新出现")
                return
            }
            guard Date() >= retryAfter else { return }
        }
        let primary = CGMainDisplayID()
        let headless = primary == kCGNullDirectDisplay ||
            (displays().count == 1 && CGDisplayVendorNumber(primary) == 0x756e6b6e)
        if headless && temporaryDisplay == nil {
            temporaryDisplay = SidecarBridge.temporaryDisplay()
            if temporaryDisplay != nil {
                report("已创建临时显示器，正在准备连接")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.tick(manual: manual)
                }
                return
            }
        }
        request(candidates[0], connect: true)
    }

    private func promote(excluding previousDisplays: Set<CGDirectDisplayID> = []) {
        let candidates = airPlayDisplays()
        let added = candidates.filter { !previousDisplays.contains($0) }
        if added.count == 1 {
            targetDisplay = added[0]
        } else if previousDisplays.isEmpty && candidates.count == 1 {
            targetDisplay = candidates[0]
        }
        guard let target = targetDisplay, candidates.contains(target) else {
            report(candidates.isEmpty ? "已连接随行，等待显示器出现" : "已连接随行，无法唯一识别 iPad 显示器")
            retryAfter = Date().addingTimeInterval(1)
            return
        }
        if extended {
            let base = displays().first { $0 != target && CGDisplayVendorNumber($0) != 0x6161706C }
            guard let base else {
                report("扩展屏需要另一块显示器")
                return
            }
            if extendDisplay(target, beside: base) {
                report("iPad 已设为扩展屏")
            } else {
                report("系统未接受扩展屏设置")
            }
            retryAfter = Date().addingTimeInterval(1)
            return
        }
        if externalExtended {
            exclusiveDisplay.restore()
            guard makeMain(target) else {
                report("系统未接受 iPad 主屏设置")
                retryAfter = Date().addingTimeInterval(1)
                return
            }
            let external = displays().filter {
                $0 != target && CGDisplayIsBuiltin($0) == 0 &&
                ![UInt32(0x6161706C), 0x5449, 0x756e6b6e].contains(CGDisplayVendorNumber($0))
            }
            var expectedX = CGDisplayBounds(target).width
            var arranged = true
            for id in external {
                let bounds = CGDisplayBounds(id)
                if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay ||
                    bounds.minX != expectedX || bounds.minY != 0 { arranged = false }
                expectedX += bounds.width
            }
            let backup = temporaryDisplay.map { SidecarBridge.displayID($0) }
            let backupReady = backup.map { CGDisplayMirrorsDisplay($0) == target } ?? true
            if arranged && backupReady {
                report(external.isEmpty ? "iPad 主屏，等待外接显示器" : "iPad 主屏 · 外接屏扩展")
                return
            }
            var right = Int32(CGDisplayBounds(target).width)
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
            for id in external {
                if CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay,
                   CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay) != .success {
                    CGCancelDisplayConfiguration(config)
                    report("系统未接受外接屏扩展设置")
                    return
                }
                guard CGConfigureDisplayOrigin(config, id, right, 0) == .success else {
                    CGCancelDisplayConfiguration(config)
                    report("系统未接受外接屏位置")
                    return
                }
                right += Int32(CGDisplayBounds(id).width)
            }
            if let temporaryDisplay {
                let backup = SidecarBridge.displayID(temporaryDisplay)
                if displays().contains(backup),
                   CGConfigureDisplayMirrorOfDisplay(config, backup, target) != .success {
                    CGCancelDisplayConfiguration(config)
                    report("系统未接受虚拟屏镜像")
                    return
                }
            }
            guard CGCompleteDisplayConfiguration(config, .forSession) == .success else {
                report("系统未接受显示器设置")
                return
            }
            retryAfter = Date().addingTimeInterval(1)
            report(external.isEmpty ? "iPad 主屏，等待外接显示器" : "iPad 主屏 · 外接屏扩展")
            return
        }
        if CGMainDisplayID() == target && CGDisplayMirrorsDisplay(target) == kCGNullDirectDisplay {
            guard makeMain(target, mirrorExternal: true) else {
                report("正在等待外接屏镜像")
                retryAfter = Date().addingTimeInterval(1)
                return
            }
            guard let temporaryDisplay else {
                self.temporaryDisplay = SidecarBridge.temporaryDisplay()
                if self.temporaryDisplay == nil {
                    report("无法准备虚拟屏，暂保留外接显示器")
                } else {
                    report("正在准备仅 iPad 模式")
                }
                retryAfter = Date().addingTimeInterval(1)
                return
            }
            let backup = SidecarBridge.displayID(temporaryDisplay)
            guard backup != target, displays().contains(backup) else {
                report("iPad 已是主显示器，等待虚拟副屏")
                return
            }
            if CGDisplayMirrorsDisplay(backup) == target {
                report(exclusiveDisplay.useOnly(target))
                return
            }
            if mirror(backup, to: target) {
                retryAfter = Date().addingTimeInterval(1)
                report("已请求镜像 iPad，等待系统确认")
            } else {
                retryAfter = Date().addingTimeInterval(30)
                report("iPad 已是主显示器，系统未接受镜像")
            }
            return
        }
        guard makeMain(target, mirrorExternal: true) else {
            report("随行已连接，系统未接受主屏切换")
            retryAfter = Date().addingTimeInterval(30)
            return
        }
        retryAfter = Date().addingTimeInterval(1)
        report("已请求切换主显示器，等待系统确认")
    }

    private func request(_ device: Any, connect: Bool) {
        guard let manager, pending == nil else { return }
        let token = UUID()
        let previousDisplays = Set(airPlayDisplays())
        pending = token
        if connect { attempts += 1 }
        report(connect ? "正在连接 iPad…" : "正在断开随行…")
        let started = SidecarBridge.request(manager, device: device, connect: connect, wired: wired) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.pending == token else { return }
                if let error {
                    let code = error as NSError
                    self.finishFailure("随行连接操作失败（\(code.domain) \(code.code)）")
                } else if connect {
                    self.retryAfter = Date().addingTimeInterval(20)
                    self.report("随行已连接，等待显示器出现")
                    self.waitForDisplay(token: token, previous: previousDisplays, remaining: 12)
                } else {
                    self.pending = nil
                    self.targetDisplay = nil
                    self.temporaryDisplay = nil
                    self.report("已断开，自动连接已暂停")
                }
            }
        }
        guard started else {
            finishFailure("当前系统的随行连接接口不可用")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
            guard let self, self.pending == token else { return }
            self.finishFailure("随行操作超时")
        }
    }

    private func waitForDisplay(token: UUID, previous: Set<CGDirectDisplayID>, remaining: Int) {
        guard pending == token else { return }
        let current = airPlayDisplays()
        if current.contains(where: { !previous.contains($0) }) || remaining == 0 {
            pending = nil
            promote(excluding: previous)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.waitForDisplay(token: token, previous: previous, remaining: remaining - 1)
        }
    }

    private func finishFailure(_ text: String) {
        pending = nil
        retryAfter = Date().addingTimeInterval(attempts <= 1 ? 10 : 25)
        log.info("随行请求失败，当前已尝试 \(self.attempts, privacy: .public) 次")
        report(text)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add(menu, message, enabled: false)
        menu.addItem(.separator())

        let names = (devices(connected: false) ?? []).compactMap { SidecarBridge.name($0) }
        for name in Set(names).sorted() {
            let choice = add(menu, name, #selector(selectDevice(_:)), enabled: pending == nil && names.filter { $0 == name }.count == 1)
            choice.representedObject = name
            choice.state = selected == name ? .on : .off
        }
        if names.isEmpty { add(menu, "未发现可选的 iPad", enabled: false) }
        if let selected, !names.contains(selected) { add(menu, "已选中 · \(selected)", enabled: false) }
        menu.addItem(.separator())

        add(menu, "仅 iPad（关闭外接显示器）", #selector(useMainDisplay), enabled: selected != nil && pending == nil).state = !extended && !externalExtended ? .on : .off
        add(menu, "iPad 主屏，外接屏扩展", #selector(useMainWithExternal), enabled: selected != nil && pending == nil).state = externalExtended ? .on : .off
        add(menu, "iPad 作为扩展屏", #selector(useExtendedDisplay), enabled: selected != nil && pending == nil).state = extended ? .on : .off
        let active = selected.map { name in matching(devices(connected: true) ?? [], name).count == 1 } ?? false
        add(menu, "断开并暂停", #selector(disconnect), enabled: active && pending == nil)
        add(menu, "自动连接与重连", #selector(toggleAutomatic)).state = automatic && !paused ? .on : .off
        add(menu, "仅通过 USB 连接", #selector(toggleWired), enabled: pending == nil).state = wired ? .on : .off
        let login = SMAppService.mainApp.status
        add(menu, "登录时打开", #selector(toggleLogin)).state = login == .enabled ? .on : .off
        if login == .requiresApproval {
            add(menu, "前往系统设置批准登录项", #selector(openLoginSettings))
        }
        menu.addItem(.separator())
        add(menu, "iPad 一键连接…", #selector(showQuickConnect))
        add(menu, "首次连接指引…", #selector(showGuide))
        add(menu, "支持开发（捐赠）…", #selector(openDonation))
        add(menu, "退出MacToPad", #selector(NSApplication.terminate(_:))).target = NSApp
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector? = nil, enabled: Bool = true) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.isEnabled = enabled
        menu.addItem(entry)
        return entry
    }

    @objc private func selectDevice(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String else { return }
        defaults.set(name, forKey: "device")
        connectNow()
    }

    @objc private func useMainDisplay() {
        defaults.set(false, forKey: "externalExtended")
        defaults.set(false, forKey: "ipadExtended")
        connectNow()
    }

    @objc private func useMainWithExternal() {
        defaults.set(false, forKey: "ipadExtended")
        defaults.set(true, forKey: "externalExtended")
        exclusiveDisplay.restore()
        connectNow()
    }

    @objc private func useExtendedDisplay() {
        exclusiveDisplay.restore()
        defaults.set(true, forKey: "ipadExtended")
        connectNow()
    }

    @objc private func connectNow() {
        paused = false
        targetDisplay = nil
        resetReconnectAttempts()
        tick(manual: true)
    }

    @objc private func disconnect() {
        exclusiveDisplay.restore()
        guard let selected, let active = devices(connected: true),
              matching(active, selected).count == 1,
              let device = matching(active, selected).first else { return }
        paused = true
        defaults.set(false, forKey: "automatic")
        request(device, connect: false)
    }

    @objc private func toggleAutomatic() {
        let enable = !automatic || paused
        defaults.set(enable, forKey: "automatic")
        paused = false
        if enable { connectNow() }
    }

    @objc private func toggleWired() {
        defaults.set(!wired, forKey: "wired")
        retryAfter = .distantPast
    }

    @objc private func toggleLogin() {
        do {
            let service = SMAppService.mainApp
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: openLoginSettings()
            default: try service.register()
            }
        } catch {
            report("设置登录项失败 · \(error.localizedDescription)")
        }
    }

    @objc private func showQuickConnect() {
        let enabled = defaults.bool(forKey: "quickConnectEnabled")
        let alert = NSAlert()
        alert.messageText = "iPad 一键连接"
        if enabled {
            let addresses = quickConnect.addresses
            alert.informativeText = """
            服务状态：\(quickConnect.status)

            在 iPad「快捷指令」中新建指令，添加「获取 URL 内容」，方法选 GET，填入下方完整地址。再将指令添加到主屏幕。

            使用时 Mac 需已登录并运行 MacToPad，两台设备连接同一局域网。地址内含专用密钥，请仅保存在自己的快捷指令中。Mac 的局域网地址变化后需更新指令。
            """
            let text = NSTextField(wrappingLabelWithString: addresses.isEmpty ? "等待服务就绪或局域网地址，请稍后重新打开。" : addresses.joined(separator: "\n\n"))
            text.isSelectable = true
            text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.preferredMaxLayoutWidth = 460
            text.frame = NSRect(x: 0, y: 0, width: 460, height: max(80, CGFloat(addresses.count) * 65))
            alert.accessoryView = text
            alert.addButton(withTitle: "关闭")
            alert.addButton(withTitle: "停用")
            if !addresses.isEmpty { alert.addButton(withTitle: "复制地址") }
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertSecondButtonReturn:
                defaults.set(false, forKey: "quickConnectEnabled")
                quickConnect.stop()
            case .alertThirdButtonReturn:
                if let address = addresses.first {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address, forType: .string)
                }
            default: break
            }
        } else {
            alert.informativeText = "开启后，你的 iPad 可以用专用局域网地址请求随行连接，并设为主显示器。服务使用本地 HTTP，请在可信局域网中使用。"
            alert.addButton(withTitle: "开启")
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                defaults.set(true, forKey: "quickConnectEnabled")
                quickConnect.start()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showQuickConnect() }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        exclusiveDisplay.restore()
        quickConnect.stop()
    }

    @objc private func openDonation() {
        if let imageURL = Bundle.main.url(forResource: "WeChatDonation", withExtension: "jpg"),
           let image = NSImage(contentsOf: imageURL) {
            showDonationCode(image)
            return
        }
        if let address = Bundle.main.object(forInfoDictionaryKey: "DonationURL") as? String,
           let url = URL(string: address),
           url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
           NSWorkspace.shared.open(url) {
            return
        }

        let alert = NSAlert()
        alert.messageText = "支持MacToPad"
        alert.informativeText = "捐赠链接暂未开放。谢谢你愿意支持开发。"
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func showDonationCode(_ image: NSImage) {
        let imageView = NSImageView(frame: NSRect(x: 0, y: 0, width: 280, height: 380))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setAccessibilityLabel("微信收款二维码")

        let alert = NSAlert()
        alert.messageText = "支持MacToPad"
        alert.informativeText = "微信扫一扫，一分也是爱 ❤️"
        alert.accessoryView = imageView
        alert.addButton(withTitle: "关闭")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func openLoginSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

if CommandLine.arguments.contains("--diagnose") {
    if let manager = SidecarBridge.manager() {
        for connected in [false, true] {
            let list = SidecarBridge.devices(manager, connected: connected)
            let state = connected ? "已连接" : "可选"
            print("\(state)设备接口：\(list == nil ? "不可用" : "正常")")
            print("\(state)设备数：\(list?.count ?? 0)")
            for device in list ?? [] {
                let status = SidecarBridge.status(device).map { String($0.uint64Value, radix: 16) } ?? "未知"
                print("  \(SidecarBridge.name(device) ?? "未命名")，状态 0x\(status)")
            }
        }
    } else {
        print("随行管理器不可用")
    }
    print("登录项：\(SMAppService.mainApp.status.rawValue)")
    print("主显示器：\(CGMainDisplayID())")
    for id in displays() {
        print("显示器 \(id)，厂商 0x\(String(CGDisplayVendorNumber(id), radix: 16))，镜像来源 \(CGDisplayMirrorsDisplay(id))，范围 \(CGDisplayBounds(id))")
    }
} else {
    let app = NSApplication.shared
    let delegate = Controller()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
