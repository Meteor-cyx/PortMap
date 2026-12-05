import Foundation

enum PortKind: String, Codable, Sendable {
    case usbC
    case magSafe
    case other
}

struct MountedDisk: Identifiable, Hashable, Sendable {
    let id: String
    let wholeDiskBSD: String       // e.g. "disk4"
    let volumeNames: [String]      // e.g. ["MyUSB"]
    let mountPaths: [String]       // e.g. ["/Volumes/MyUSB"]
}

struct PowerDeliveryInfo: Equatable, Sendable {
    let sourceName: String         // e.g. "USB-PD"
    let watts: Double              // e.g. 45.0
    let voltageV: Double           // e.g. 20.0
    let currentA: Double           // e.g. 2.25

    var shortLabel: String {
        if watts.truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.0fW", watts)
        }
        return String(format: "%.1fW", watts)
    }

    var detailLabel: String {
        String(format: "%.0fV · %.2fA", voltageV, currentA)
    }
}

struct USBDeviceNode: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let vendorName: String?
    let vendorID: Int
    let productID: Int
    let locationID: UInt32
    let speedCode: Int
    let deviceClass: Int
    let isHub: Bool
    let isBillboard: Bool
    /// True when parent USB Hub port reports `usb-port-type == 1` (DeviceRemovable = non-removable / soldered inside dock).
    let isNonRemovable: Bool
    let bsdInterfaces: [String]
    let mountedDisks: [MountedDisk]
    let children: [USBDeviceNode]

    var vidPidKey: String {
        String(format: "%04x:%04x", vendorID, productID)
    }

    var displayTitle: String {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            return cleaned
        }
        if let v = vendorName, !v.isEmpty {
            return "\(v) (\(vidPidKey))"
        }
        return "USB 设备 (\(vidPidKey))"
    }

    var speedBadge: String {
        switch speedCode {
        case 0: return "1.5M"
        case 1: return "12M"
        case 2: return "480M"
        case 3: return "5G"
        case 4: return "10G"
        case 5: return "20G"
        default: return "USB"
        }
    }

    var isHighSpeedPlus: Bool {
        speedCode >= 3
    }

    func flattened() -> [USBDeviceNode] {
        [self] + children.flatMap { $0.flattened() }
    }
}

struct PhysicalPort: Identifiable, Equatable, Sendable {
    let id: String                     // e.g. "Port-USB-C@1"
    let displayName: String            // e.g. "USB-C 1"
    let portKind: PortKind
    let portNumber: Int
    let connectionActive: Bool
    let plugOrientation: Int           // 0 = none, 1 = A, 2 = B
    let displayPortActive: Bool
    let displayPortDetail: String?     // e.g. "2 Lanes · HBR2" when a display is actually linked
    let thunderboltActive: Bool
    let powerIn: PowerDeliveryInfo?
    let usbRoots: [USBDeviceNode]

    var allUSBDevices: [USBDeviceNode] {
        usbRoots.flatMap { $0.flattened() }
    }

    var orientationBadge: String? {
        switch plugOrientation {
        case 1: return "A面"
        case 2: return "B面"
        default: return nil
        }
    }

    var isEffectivelyConnected: Bool {
        connectionActive || powerIn != nil || !usbRoots.isEmpty || displayPortActive || thunderboltActive
    }
}

struct DockProfile: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var icon: String
    var accentColor: String            // "cyan", "blue", "indigo", "teal", "orange", "purple"
    /// Fingerprints used to recognize this dock (VID:PID lowercase hex).
    var signatureKeys: [String]
    /// Internal hub / billboard VID:PIDs collapsed into the dock body.
    var internalKeys: [String]
    /// Built-in dock peripherals (e.g. onboard 2.5G LAN) mapped to friendly labels.
    var builtInFeatureLabels: [String: String]
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        icon: String = "dock.rectangle",
        accentColor: String = "cyan",
        signatureKeys: [String],
        internalKeys: [String],
        builtInFeatureLabels: [String: String],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.accentColor = accentColor
        self.signatureKeys = signatureKeys
        self.internalKeys = internalKeys
        self.builtInFeatureLabels = builtInFeatureLabels
        self.createdAt = createdAt
    }
}

struct DockFeatureNode: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String?
    let icon: String
    let badge: String?
    let accent: String
}

struct ResolvedDock: Equatable, Sendable {
    let profile: DockProfile
    let isAutoDetected: Bool
    let builtInFeatures: [DockFeatureNode]
    let externalDevices: [USBDeviceNode]
    let rawUSBCount: Int
}
