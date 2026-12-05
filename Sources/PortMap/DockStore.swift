import Foundation
import Observation

@MainActor
@Observable
final class PortMapStore {
    var ports: [PhysicalPort] = []
    var docks: [DockProfile] = []
    var reverseUSBCOrder: Bool {
        didSet {
            UserDefaults.standard.set(reverseUSBCOrder, forKey: Self.orderPrefKey)
        }
    }
    var showRawTreeForPortIDs: Set<String> = []
    var statusMessage: String?
    var lastUpdated: Date = Date()

    private let scanner = IOKitPortScanner()
    private let docksFileURL: URL
    private static let orderPrefKey = "PortMap.reverseUSBCOrder"

    init() {
        self.reverseUSBCOrder = UserDefaults.standard.bool(forKey: Self.orderPrefKey)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("PortMap", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.docksFileURL = dir.appendingPathComponent("docks.json")
        loadDocks()
        refresh()
        scanner.startMonitoring { [weak self] in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    var orderedPorts: [PhysicalPort] {
        let magSafe = ports.filter { $0.portKind == .magSafe }.sorted { $0.portNumber < $1.portNumber }
        let usbC = ports.filter { $0.portKind == .usbC }.sorted {
            reverseUSBCOrder ? $0.portNumber > $1.portNumber : $0.portNumber < $1.portNumber
        }
        return magSafe + usbC
    }

    var connectedCount: Int {
        ports.filter(\.isEffectivelyConnected).count
    }

    func refresh() {
        let scanned = scanner.scanPhysicalPorts()
        self.ports = scanned
        self.lastUpdated = Date()
    }

    func toggleUSBCOrder() {
        reverseUSBCOrder.toggle()
    }

    func toggleRawTree(for portID: String) {
        if showRawTreeForPortIDs.contains(portID) {
            showRawTreeForPortIDs.remove(portID)
        } else {
            showRawTreeForPortIDs.insert(portID)
        }
    }

    // MARK: - Dock Registration & Auto-Detection

    func suggestDraft(for port: PhysicalPort) -> DockDraft {
        let all = port.allUSBDevices
        let rootIDs = Set(port.usbRoots.map(\.id))

        let billboardCandidate = all.first(where: \.isBillboard) ?? all.first { dev in
            let lower = dev.name.lowercased()
            return !dev.isHub && (lower.contains("hub") || lower.contains("dock") || lower.contains("adapter"))
        }
        let suggestedName = inferDockName(from: all, billboard: billboardCandidate)

        var candidates: [DockCandidateDevice] = []
        var seenKeys: Set<String> = []
        for dev in all {
            let key = dev.vidPidKey
            guard seenKeys.insert(key).inserted else { continue }

            let isRootHub = rootIDs.contains(dev.id) && dev.isHub
            let defaultRole: DockCandidateRole
            if isRootHub || dev.isBillboard || (dev.isNonRemovable && dev.isHub) {
                defaultRole = .internalPlumbing
            } else if dev.isNonRemovable {
                defaultRole = .builtInFeature
            } else {
                defaultRole = .externalPeripheral
            }

            candidates.append(
                DockCandidateDevice(
                    vidPidKey: key,
                    title: dev.displayTitle,
                    vendor: dev.vendorName ?? "",
                    speedBadge: dev.speedBadge,
                    bsdTag: dev.bsdInterfaces.first,
                    isNonRemovable: dev.isNonRemovable,
                    role: defaultRole
                )
            )
        }

        return DockDraft(
            portID: port.id,
            name: suggestedName,
            accentColor: "teal",
            candidates: candidates
        )
    }

    private func inferDockName(from devices: [USBDeviceNode], billboard: USBDeviceNode?) -> String {
        if let bb = billboard {
            if let v = bb.vendorName, !v.isEmpty, !bb.name.localizedCaseInsensitiveContains(v) {
                return "\(v) \(bb.name)"
            }
            return bb.displayTitle
        }
        if let firstHub = devices.first(where: \.isHub), let v = firstHub.vendorName, !v.isEmpty {
            return "\(v) USB-C 拓展坞"
        }
        return "USB-C 拓展坞"
    }

    func registerDock(from draft: DockDraft) {
        let internalKeys = draft.candidates
            .filter { $0.role == .internalPlumbing }
            .map(\.vidPidKey)
        var builtInLabels: [String: String] = [:]
        for item in draft.candidates where item.role == .builtInFeature {
            builtInLabels[item.vidPidKey] = item.title
        }
        let signatureKeys = Array(Set(internalKeys + Array(builtInLabels.keys))).sorted()
        guard !signatureKeys.isEmpty else {
            statusMessage = "请至少勾选一个属于拓展坞本身的芯片/网口"
            return
        }

        let cleanName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = DockProfile(
            name: cleanName.isEmpty ? "未命名拓展坞" : cleanName,
            accentColor: draft.accentColor,
            signatureKeys: signatureKeys,
            internalKeys: internalKeys,
            builtInFeatureLabels: builtInLabels
        )
        // Replace existing profile with identical signature if re-customized
        docks.removeAll { Set($0.signatureKeys) == Set(signatureKeys) }
        docks.insert(profile, at: 0)
        saveDocks()
        statusMessage = "已保存拓展坞配置：\(profile.name)"
    }

    func deleteDock(_ profile: DockProfile) {
        docks.removeAll { $0.id == profile.id }
        saveDocks()
    }

    func resolveDock(for port: PhysicalPort) -> ResolvedDock? {
        let all = port.allUSBDevices
        guard !all.isEmpty else { return nil }
        let presentKeys = Set(all.map(\.vidPidKey))

        // 1. User-saved custom DockProfile takes priority
        var bestMatch: (DockProfile, Int)?
        for profile in docks {
            let sigSet = Set(profile.signatureKeys)
            let matched = presentKeys.intersection(sigSet)
            let threshold = sigSet.count == 1 ? 1 : min(2, sigSet.count)
            if matched.count >= threshold {
                if bestMatch == nil || matched.count > bestMatch!.1 {
                    bestMatch = (profile, matched.count)
                }
            }
        }

        if let saved = bestMatch?.0 {
            return buildResolvedDock(for: port, profile: saved, isAutoDetected: false, useHardwareFlags: false)
        }

        // 2. Zero-config Hardware Auto-Detection:
        //    Root USB Hub + (USB Billboard Class 17 OR any non-removable soldered internal child)
        let hasRootHub = port.usbRoots.contains(where: \.isHub)
        let hasDockHardwareSignal = all.contains { $0.isBillboard || $0.isNonRemovable }
        guard hasRootHub && hasDockHardwareSignal else {
            return nil
        }

        let billboard = all.first(where: \.isBillboard)
        let autoName = inferDockName(from: all, billboard: billboard)
        let rootIDs = Set(port.usbRoots.map(\.id))

        let internalKeys = Array(Set(all.filter { dev in
            (rootIDs.contains(dev.id) && dev.isHub) || dev.isBillboard || (dev.isNonRemovable && dev.isHub)
        }.map(\.vidPidKey))).sorted()

        var builtInLabels: [String: String] = [:]
        for dev in all where dev.isNonRemovable && !dev.isHub && !dev.isBillboard {
            builtInLabels[dev.vidPidKey] = dev.displayTitle
        }

        let autoProfile = DockProfile(
            name: autoName,
            accentColor: "teal",
            signatureKeys: Array(Set(internalKeys + Array(builtInLabels.keys))).sorted(),
            internalKeys: internalKeys,
            builtInFeatureLabels: builtInLabels
        )
        return buildResolvedDock(for: port, profile: autoProfile, isAutoDetected: true, useHardwareFlags: true)
    }

    private func buildResolvedDock(
        for port: PhysicalPort,
        profile: DockProfile,
        isAutoDetected: Bool,
        useHardwareFlags: Bool
    ) -> ResolvedDock {
        let all = port.allUSBDevices
        let rootIDs = Set(port.usbRoots.map(\.id))
        let internalSet = Set(profile.internalKeys)
        let builtInMap = profile.builtInFeatureLabels

        var features: [DockFeatureNode] = []
        var external: [USBDeviceNode] = []
        var seenBuiltIn: Set<String> = []

        if port.displayPortActive {
            features.append(
                DockFeatureNode(
                    id: "dp-\(port.id)",
                    title: "DisplayPort 显示器",
                    subtitle: port.displayPortDetail ?? "DP Alt Mode",
                    icon: "display",
                    badge: "DP",
                    accent: "purple"
                )
            )
        }
        if port.thunderboltActive {
            features.append(
                DockFeatureNode(
                    id: "tb-\(port.id)",
                    title: "Thunderbolt / USB4 隧道",
                    subtitle: "高速通道已连接",
                    icon: "bolt.horizontal.fill",
                    badge: "USB4",
                    accent: "blue"
                )
            )
        }
        if let pd = port.powerIn {
            features.append(
                DockFeatureNode(
                    id: "pd-\(port.id)",
                    title: "PD 反向供电 \(pd.shortLabel)",
                    subtitle: "\(pd.sourceName) · \(pd.detailLabel)",
                    icon: "bolt.fill",
                    badge: pd.shortLabel,
                    accent: "green"
                )
            )
        }

        func walk(_ node: USBDeviceNode) {
            let key = node.vidPidKey
            let isInternal: Bool
            let builtInLabel: String?

            if useHardwareFlags {
                isInternal = (rootIDs.contains(node.id) && node.isHub) || node.isBillboard || (node.isNonRemovable && node.isHub)
                builtInLabel = (!isInternal && node.isNonRemovable) ? node.displayTitle : nil
            } else {
                isInternal = internalSet.contains(key)
                builtInLabel = builtInMap[key]
            }

            if isInternal {
                for child in node.children {
                    walk(child)
                }
            } else if let label = builtInLabel {
                if seenBuiltIn.insert(node.id).inserted {
                    let ifaceSub = node.bsdInterfaces.isEmpty ? nil : node.bsdInterfaces.joined(separator: ", ")
                    features.append(
                        DockFeatureNode(
                            id: node.id,
                            title: label,
                            subtitle: ifaceSub ?? node.vendorName,
                            icon: node.bsdInterfaces.isEmpty ? "cpu" : "network",
                            badge: node.speedBadge,
                            accent: "blue"
                        )
                    )
                }
                for child in node.children {
                    walk(child)
                }
            } else {
                external.append(node)
            }
        }

        for root in port.usbRoots {
            walk(root)
        }

        return ResolvedDock(
            profile: profile,
            isAutoDetected: isAutoDetected,
            builtInFeatures: features,
            externalDevices: external,
            rawUSBCount: all.count
        )
    }

    func ejectDisk(_ disk: MountedDisk) {
        Task {
            let (ok, msg) = await IOKitPortScanner.ejectDisk(wholeDiskBSD: disk.wholeDiskBSD)
            statusMessage = ok ? "已安全弹出 \(disk.volumeNames.first ?? disk.wholeDiskBSD)" : "弹出失败：\(msg)"
            refresh()
        }
    }

    // MARK: - Persistence

    private func loadDocks() {
        guard let data = try? Data(contentsOf: docksFileURL),
              let decoded = try? JSONDecoder().decode([DockProfile].self, from: data) else {
            return
        }
        self.docks = decoded
    }

    private func saveDocks() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(docks) {
            try? data.write(to: docksFileURL, options: .atomic)
        }
    }
}

enum DockCandidateRole: String, CaseIterable, Sendable {
    case internalPlumbing = "拓展坞本体"
    case builtInFeature = "拓展坞自带口"
    case externalPeripheral = "外接设备"
}

struct DockCandidateDevice: Identifiable, Sendable {
    var id: String { vidPidKey }
    let vidPidKey: String
    let title: String
    let vendor: String
    let speedBadge: String
    let bsdTag: String?
    let isNonRemovable: Bool
    var role: DockCandidateRole
}

struct DockDraft: Identifiable, Sendable {
    var id: String { portID }
    let portID: String
    var name: String
    var accentColor: String
    var candidates: [DockCandidateDevice]
}
