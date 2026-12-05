import AppKit
import SwiftUI

@main
struct PortMapLauncher {
    static func main() {
        if CommandLine.arguments.contains("--dump") {
            let scanner = IOKitPortScanner()
            for port in scanner.scanPhysicalPorts() {
                print("PORT: \(port.id) (\(port.displayName)) active=\(port.isEffectivelyConnected) ori=\(port.orientationBadge ?? "-") dp=\(port.displayPortActive) tb=\(port.thunderboltActive)")
                if let pd = port.powerIn {
                    print("  POWER: \(pd.sourceName) \(pd.shortLabel) (\(pd.detailLabel))")
                }
                func dumpNode(_ n: USBDeviceNode, indent: String) {
                    let ifaces = n.bsdInterfaces.isEmpty ? "" : " ifaces=\(n.bsdInterfaces)"
                    let disks = n.mountedDisks.isEmpty ? "" : " disks=\(n.mountedDisks.map(\.wholeDiskBSD))"
                    let hw = "\(n.isBillboard ? " [Billboard]" : "")\(n.isNonRemovable ? " [内置]" : " [外接]")"
                    print("\(indent)- \(n.displayTitle) [\(n.vendorName ?? "?")] \(n.vidPidKey) \(n.speedBadge)\(hw)\(ifaces)\(disks)")
                    for c in n.children { dumpNode(c, indent: indent + "  ") }
                }
                for r in port.usbRoots { dumpNode(r, indent: "  ") }
            }
            Foundation.exit(0)
        }

        let app = NSApplication.shared
        let delegate = PortMapAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class PortMapAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = PortMapStore()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var fallbackPanel: NSPanel?
    private var titleUpdateTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupPopover()

        // Keep status bar count synced cleanly
        titleUpdateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateStatusButtonTitle()
            }
        }

        // Automatically show UI once on launch so user immediately sees it (even on notch MacBooks)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.showUI()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showUI()
        return true
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(
                systemSymbolName: "cable.connector.horizontal",
                accessibilityDescription: "PortMap"
            )
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(toggleUI(_:))
        }
        self.statusItem = item
        updateStatusButtonTitle()
    }

    private func updateStatusButtonTitle() {
        guard let button = statusItem?.button else { return }
        let count = store.connectedCount
        button.title = count > 0 ? " \(count)" : ""
    }

    private func setupPopover() {
        popover.contentSize = NSSize(width: 720, height: 400)
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let hosting = NSHostingController(rootView: PortMapRootView(store: store))
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
    }

    @objc private func toggleUI(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
            return
        }
        if let panel = fallbackPanel, panel.isVisible {
            panel.orderOut(sender)
            return
        }
        showUI()
    }

    private func showUI() {
        store.refresh()
        updateStatusButtonTitle()
        NSApplication.shared.activate(ignoringOtherApps: true)

        if let button = statusItem?.button,
           let btnWindow = button.window,
           btnWindow.isVisible,
           btnWindow.frame.width > 0,
           !isLikelyHiddenBehindNotch(btnWindow.frame) {
            fallbackPanel?.orderOut(nil)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        } else {
            showFallbackPanel()
        }
    }

    private func isLikelyHiddenBehindNotch(_ statusFrame: NSRect) -> Bool {
        guard let screen = NSScreen.main else { return false }
        // If menu bar overflowed, macOS pushes status items off-screen or into notch zone
        if statusFrame.maxX <= 0 || statusFrame.minX >= screen.frame.maxX {
            return true
        }
        if let auxRight = screen.auxiliaryTopRightArea {
            return statusFrame.minX < auxRight.minX
        }
        return false
    }

    private func showFallbackPanel() {
        if fallbackPanel == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 400),
                styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.title = "PortMap"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isMovableByWindowBackground = true
            let hosting = NSHostingController(
                rootView: PortMapRootView(store: store).background(.ultraThinMaterial)
            )
            hosting.sizingOptions = [.preferredContentSize]
            panel.contentViewController = hosting
            self.fallbackPanel = panel
        }

        if let panel = fallbackPanel {
            if let screen = NSScreen.main {
                let vis = screen.visibleFrame
                let size = panel.frame.size
                let x = vis.maxX - size.width - 16
                let y = vis.maxY - size.height - 12
                panel.setFrameOrigin(NSPoint(x: x, y: y))
            }
            panel.makeKeyAndOrderFront(nil)
        }
    }
}
