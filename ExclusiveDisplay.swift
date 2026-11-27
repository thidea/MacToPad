import AppKit
import CoreGraphics
import Darwin

final class ExclusiveDisplay {
    private let defaults = UserDefaults.standard
    private var disabled: [CGDirectDisplayID] = []
    private var lastChange = Date.distantPast

    private typealias Configure = @convention(c) (CGDisplayConfigRef, CGDirectDisplayID, Bool) -> Int32
    private var configure: Configure? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSConfigureDisplayEnabled") else { return nil }
        return unsafeBitCast(symbol, to: Configure.self)
    }

    private var session: String {
        let info = CGSessionCopyCurrentDictionary() as? [String: Any]
        var length = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &length, nil, 0) == 0, length > 0,
              let sessionID = info?["kCGSSessionIDKey"] else { return "" }
        var bytes = [CChar](repeating: 0, count: length)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0 else { return "" }
        return "\(String(cString: bytes))-\(sessionID)"
    }

    init() {
        // Recover only records from this WindowServer session.
        if !session.isEmpty, defaults.string(forKey: "disabledDisplaySession") == session {
            disabled = (defaults.array(forKey: "disabledDisplayIDs") as? [NSNumber] ?? []).map { $0.uint32Value }
        }
        restore()
    }

    private func save() {
        defaults.set(disabled.map { NSNumber(value: $0) }, forKey: "disabledDisplayIDs")
        defaults.set(session, forKey: "disabledDisplaySession")
        defaults.synchronize()
    }

    private func online() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    func restore() {
        guard !disabled.isEmpty, let configure else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        for id in disabled {
            guard configure(config, id, true) == 0 else {
                CGCancelDisplayConfiguration(config)
                return
            }
        }
        _ = CGCompleteDisplayConfiguration(config, .forSession)
        disabled.removeAll { online().contains($0) }
        save()
        lastChange = Date()
    }

    func useOnly(_ target: CGDirectDisplayID) -> String {
        guard online().contains(target), CGMainDisplayID() == target else {
            return "等待 iPad 主屏就绪"
        }
        guard Date().timeIntervalSince(lastChange) >= 3 else { return "正在确认显示器状态" }
        // Exclude Sidecar/AirPlay and our virtual bootstrap display.
        let others = online().filter {
            $0 != target && CGDisplayIsBuiltin($0) == 0 &&
            CGDisplayVendorNumber($0) != 0x6161706C &&
            CGDisplayVendorNumber($0) != 0x5449 &&
            CGDisplayVendorNumber($0) != 0x756e6b6e
        }
        guard !others.isEmpty else { return "iPad 已是唯一使用中的实体显示器" }
        guard let configure else { return "此系统不支持关闭外接显示器" }
        for id in others where !disabled.contains(id) { disabled.append(id) }
        save()
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return "无法关闭外接显示器"
        }
        for id in others {
            guard configure(config, id, false) == 0 else {
                CGCancelDisplayConfiguration(config)
                return "系统未接受关闭外接显示器"
            }
        }
        _ = CGCompleteDisplayConfiguration(config, .forSession)
        lastChange = Date()
        return "正在关闭外接显示器"
    }
}
