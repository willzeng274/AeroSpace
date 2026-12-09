import AppKit
import Carbon
import SwiftUI

private let iconSide: CGFloat = 50

/// Shows which app holds Secure Input while it keeps AeroSpace's keyboard shortcuts from working.
public final class SecureInputPanel: NSPanelHud {
    @MainActor public static var shared: SecureInputPanel = SecureInputPanel()
    private var shownOwner: SecureInputOwner?

    override private init() {
        super.init()
        ignoresMouseEvents = true
    }

    @MainActor
    public func refresh() {
        guard let activeMode, TrayMenuModel.shared.isEnabled,
              config.modes[activeMode]?.bindings.isEmpty == false, IsSecureEventInputEnabled()
        else {
            close()
            return
        }
        // macOS reports a different owner as the frontmost app changes.
        let owner = reportedSecureInputOwner()
        if isVisible && owner == shownOwner { return }
        shownOwner = owner

        let hostingView = NSHostingView(rootView: SecureInputView(owner: owner))
        let size = hostingView.fittingSize
        hostingView.frame = NSRect(origin: .zero, size: size)
        contentView?.subviews.removeAll()
        contentView?.addSubview(hostingView)
        let x = mainMonitorInfo.width - size.width - 20
        setFrame(NSRect(x: x, y: 20, width: size.width, height: size.height), display: true)
        orderFrontRegardless()
    }
}

/// The app macOS reports as holding Secure Input. All fields are nil when it reports none.
private struct SecureInputOwner: Equatable {
    var pid: pid_t?
    var name: String?
    var icon: NSImage?

    static func == (lhs: SecureInputOwner, rhs: SecureInputOwner) -> Bool { lhs.pid == rhs.pid }
}

private struct SecureInputView: View {
    let owner: SecureInputOwner

    var body: some View {
        if let icon = owner.icon {
            Image(nsImage: icon)
                .resizable()
                .frame(width: iconSide, height: iconSide)
        } else {
            Text(owner.name ?? "Secure Input")
                .font(.title3)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}

private func secureInputOwnerPid(in sessions: [[String: Any]]) -> pid_t? {
    guard let session = sessions.first(where: { $0[kCGSessionOnConsoleKey] as? Bool == true }) else { return nil }
    guard let value = session["kCGSSessionSecureInputPID"] as? Int, value > 0 else { return nil }
    guard let pid = pid_t(exactly: value) else { return nil }
    return pid
}

@MainActor private func reportedSecureInputOwner() -> SecureInputOwner {
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    if root == MACH_PORT_NULL { return SecureInputOwner() }
    defer { IOObjectRelease(root) }

    guard let sessions = unsafe IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0) else { return SecureInputOwner() }
    guard let sessions = unsafe sessions.takeRetainedValue() as? [[String: Any]] else { return SecureInputOwner() }
    guard let pid = secureInputOwnerPid(in: sessions) else { return SecureInputOwner() }

    let app = NSRunningApplication(processIdentifier: pid)
    return SecureInputOwner(pid: pid, name: app?.localizedName ?? processName(pid), icon: app?.icon)
}

private func processName(_ pid: pid_t) -> String? {
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
    let length = unsafe proc_name(pid, &buffer, UInt32(buffer.count))
    return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
}
