import AppKit
import SwiftUI

// MARK: - Smooth Cubic Bézier Left-Extending Tree Connector

private struct BranchEndpoints {
    var parentLeading: Anchor<CGPoint>? = nil
    var childTrailings: [Anchor<CGPoint>] = []
}

private struct BranchEndpointsKey: PreferenceKey {
    static let defaultValue = BranchEndpoints()
    static func reduce(value: inout BranchEndpoints, nextValue: () -> BranchEndpoints) {
        let next = nextValue()
        if let p = next.parentLeading {
            value.parentLeading = p
        }
        value.childTrailings.append(contentsOf: next.childTrailings)
    }
}

/// Renders `children` stacked vertically on the LEFT and `parent` on the RIGHT,
/// connected by pixel-accurate cubic Bézier curves from `parent`'s left center
/// to each direct child's right center (zero protruding vertical stubs).
struct LeftBranchContainer<Children: View, Parent: View>: View {
    let hasChildren: Bool
    var spacing: CGFloat = 24
    var lineOpacity: Double = 0.24
    var lineWidth: CGFloat = 1.25
    @ViewBuilder let children: () -> Children
    @ViewBuilder let parent: () -> Parent

    var body: some View {
        HStack(alignment: .center, spacing: hasChildren ? spacing : 0) {
            if hasChildren {
                VStack(alignment: .trailing, spacing: 6) {
                    children()
                }
            }

            parent()
                .anchorPreference(key: BranchEndpointsKey.self, value: .leading) {
                    BranchEndpoints(parentLeading: $0, childTrailings: [])
                }
        }
        .backgroundPreferenceValue(BranchEndpointsKey.self) { endpoints in
            GeometryReader { geo in
                Canvas { ctx, _ in
                    guard let pAnchor = endpoints.parentLeading, !endpoints.childTrailings.isEmpty else {
                        return
                    }
                    let p = geo[pAnchor]
                    var path = Path()
                    for cAnchor in endpoints.childTrailings {
                        let c = geo[cAnchor]
                        let dx = max(8, abs(p.x - c.x) * 0.55)
                        path.move(to: p)
                        path.addCurve(
                            to: c,
                            control1: CGPoint(x: p.x - dx, y: p.y),
                            control2: CGPoint(x: c.x + dx, y: c.y)
                        )
                    }
                    ctx.stroke(
                        path,
                        with: .color(.primary.opacity(lineOpacity)),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
    }
}

private extension View {
    /// Marks a direct child row so its parent `LeftBranchContainer` draws a curve to its exact trailing center.
    /// Using `.anchorPreference` replaces any inner `BranchEndpointsKey` from nested subtrees.
    func treeBranchChild() -> some View {
        self.anchorPreference(key: BranchEndpointsKey.self, value: .trailing) {
            BranchEndpoints(parentLeading: nil, childTrailings: [$0])
        }
    }
}

// MARK: - Root Popover View

struct PortMapRootView: View {
    @Bindable var store: PortMapStore
    @State private var activeDraft: DockDraft?
    @State private var showDockManager = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.28)

            if let draft = activeDraft {
                DockRegistrationPanel(
                    draft: draft,
                    onCancel: { activeDraft = nil },
                    onSave: { finalDraft in
                        store.registerDock(from: finalDraft)
                        activeDraft = nil
                    }
                )
            } else if showDockManager {
                DockManagerPanel(
                    store: store,
                    onClose: { showDockManager = false }
                )
            } else {
                spatialTopologyCanvas
            }

            Divider().opacity(0.28)
            footerBar
        }
        .frame(width: 720)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "cable.connector.horizontal")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("PortMap")
                    .font(.system(size: 13.5, weight: .semibold))
                HStack(spacing: 4) {
                    Circle()
                        .fill(store.connectedCount > 0 ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 6, height: 6)
                    Text("\(store.connectedCount)/\(store.orderedPorts.count) 已连接")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 2)
            }

            Spacer()

            HeaderIconButton(
                systemName: "arrow.up.arrow.down",
                help: "调换 USB-C 1 / 2 上下物理顺序"
            ) {
                store.toggleUSBCOrder()
            }

            HeaderIconButton(
                systemName: "dock.rectangle",
                badgeCount: store.docks.count,
                help: "管理已注册的拓展坞"
            ) {
                activeDraft = nil
                showDockManager.toggle()
            }

            HeaderIconButton(
                systemName: "arrow.clockwise",
                help: "立即刷新 IOKit 状态"
            ) {
                store.refresh()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    // MARK: - Spatial Canvas

    private var spatialTopologyCanvas: some View {
        ScrollView([.horizontal, .vertical], showsIndicators: true) {
            VStack(alignment: .trailing, spacing: 14) {
                ForEach(store.orderedPorts) { port in
                    PortSpatialRow(
                        port: port,
                        resolvedDock: store.resolveDock(for: port),
                        showRawTree: store.showRawTreeForPortIDs.contains(port.id),
                        onToggleRaw: { store.toggleRawTree(for: port.id) },
                        onRegisterDock: {
                            showDockManager = false
                            activeDraft = store.suggestDraft(for: port)
                        },
                        onEjectDisk: { disk in
                            store.ejectDisk(disk)
                        }
                    )
                }
            }
            .frame(minWidth: 688, alignment: .trailing)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .frame(maxHeight: 520)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 8) {
            if let msg = store.statusMessage {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("上次更新 \(store.lastUpdated.formatted(date: .omitted, time: .standard))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Button("退出") {
                NSApplication.shared.terminate(nil)
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }
}

private struct HeaderIconButton: View {
    let systemName: String
    var badgeCount: Int = 0
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: systemName)
                    .font(.system(size: 12, weight: .medium))
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                }
            }
            .foregroundStyle(isHovered ? .primary : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(isHovered ? 0.09 : 0.0))
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

// MARK: - Single Physical Port Row

struct PortSpatialRow: View {
    let port: PhysicalPort
    let resolvedDock: ResolvedDock?
    let showRawTree: Bool
    let onToggleRaw: () -> Void
    let onRegisterDock: () -> Void
    let onEjectDisk: (MountedDisk) -> Void

    private var indicatorColor: Color {
        if !port.isEffectivelyConnected {
            return .secondary.opacity(0.35)
        }
        if let dock = resolvedDock {
            return subtleTint(dock.profile.accentColor)
        }
        if !port.usbRoots.isEmpty || port.displayPortActive || port.thunderboltActive {
            return .blue
        }
        return .green
    }

    private var extraFeatures: [DockFeatureNode] {
        var list: [DockFeatureNode] = []
        if let pd = port.powerIn {
            list.append(
                DockFeatureNode(
                    id: "raw-pd-\(port.id)",
                    title: "\(pd.sourceName) \(pd.shortLabel)",
                    subtitle: pd.detailLabel,
                    icon: "bolt.fill",
                    badge: pd.shortLabel,
                    accent: "green"
                )
            )
        }
        if port.displayPortActive {
            list.append(
                DockFeatureNode(
                    id: "raw-dp-\(port.id)",
                    title: "DisplayPort 显示器",
                    subtitle: port.displayPortDetail ?? "DP Alt Mode",
                    icon: "display",
                    badge: "DP",
                    accent: "purple"
                )
            )
        }
        if port.thunderboltActive {
            list.append(
                DockFeatureNode(
                    id: "raw-tb-\(port.id)",
                    title: "Thunderbolt / USB4",
                    subtitle: "高速隧道",
                    icon: "bolt.horizontal.fill",
                    badge: "USB4",
                    accent: "blue"
                )
            )
        }
        return list
    }

    var body: some View {
        if !port.isEffectivelyConnected {
            HStack(alignment: .center, spacing: 0) {
                Text("空闲")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Color.primary.opacity(0.025))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
                            .foregroundStyle(Color.primary.opacity(0.10))
                    )

                Path { p in
                    p.move(to: CGPoint(x: 0, y: 0.75))
                    p.addLine(to: CGPoint(x: 24, y: 0.75))
                }
                .stroke(style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .foregroundStyle(Color.primary.opacity(0.12))
                .frame(width: 24, height: 1.5)

                portChassisBlock
            }
        } else if let dock = resolvedDock, !showRawTree {
            LeftBranchContainer(hasChildren: true, spacing: 26, lineOpacity: 0.28) {
                RegisteredDockSubtreeView(
                    dock: dock,
                    onToggleRaw: onToggleRaw,
                    onCustomizeDock: onRegisterDock,
                    onEjectDisk: onEjectDisk
                )
                .treeBranchChild()
            } parent: {
                portChassisBlock
            }
        } else {
            LeftBranchContainer(
                hasChildren: !extraFeatures.isEmpty || !port.usbRoots.isEmpty,
                spacing: 26,
                lineOpacity: 0.26
            ) {
                ForEach(extraFeatures) { feat in
                    FeatureRowCard(feature: feat)
                        .treeBranchChild()
                }
                ForEach(port.usbRoots) { root in
                    LeftExtendingUSBNodeView(node: root, onEjectDisk: onEjectDisk)
                        .treeBranchChild()
                }
            } parent: {
                portChassisBlock
            }
        }
    }

    private var portChassisBlock: some View {
        MacBookChassisPortBlock(
            port: port,
            indicatorColor: indicatorColor,
            canRegisterDock: resolvedDock == nil && !port.usbRoots.isEmpty,
            isMatchedDockInRawMode: resolvedDock != nil && showRawTree,
            onRegisterDock: onRegisterDock,
            onToggleRaw: onToggleRaw
        )
    }
}

// MARK: - Right-Side MacBook Chassis Block

struct MacBookChassisPortBlock: View {
    let port: PhysicalPort
    let indicatorColor: Color
    let canRegisterDock: Bool
    let isMatchedDockInRawMode: Bool
    let onRegisterDock: () -> Void
    let onToggleRaw: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Capsule()
                .fill(indicatorColor)
                .frame(width: 3.5, height: port.portKind == .magSafe ? 22 : 18)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(port.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(port.isEffectivelyConnected ? .primary : .secondary)
                    if let ori = port.orientationBadge {
                        Text(ori)
                            .font(.system(size: 9.5, weight: .medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.secondary)
                    }
                }

                Text(port.id)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                if canRegisterDock {
                    Button(action: onRegisterDock) {
                        HStack(spacing: 3) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 9.5))
                            Text("注册拓展坞")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                } else if isMatchedDockInRawMode {
                    Button(action: onToggleRaw) {
                        Text("收起拓展坞视图")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 9)
        .padding(.leading, 7)
        .padding(.trailing, 9)
        .frame(width: 132, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(port.isEffectivelyConnected ? 0.065 : 0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(port.isEffectivelyConnected ? 0.13 : 0.07), lineWidth: 0.75)
        )
    }
}

// MARK: - Registered Dock Subtree

struct RegisteredDockSubtreeView: View {
    let dock: ResolvedDock
    let onToggleRaw: () -> Void
    let onCustomizeDock: () -> Void
    let onEjectDisk: (MountedDisk) -> Void

    private var accent: Color { subtleTint(dock.profile.accentColor) }
    private var hasBranches: Bool { !dock.builtInFeatures.isEmpty || !dock.externalDevices.isEmpty }

    var body: some View {
        LeftBranchContainer(hasChildren: hasBranches, spacing: 26, lineOpacity: 0.26) {
            ForEach(dock.builtInFeatures) { feat in
                FeatureRowCard(feature: feat)
                    .treeBranchChild()
            }
            ForEach(dock.externalDevices) { dev in
                LeftExtendingUSBNodeView(node: dev, onEjectDisk: onEjectDisk)
                    .treeBranchChild()
            }
        } parent: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(accent)
                        .frame(width: 7, height: 7)
                    Text(dock.profile.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(2)
                }

                HStack(spacing: 6) {
                    Text(dock.isAutoDetected ? "自动识别" : "已保存")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 4)

                    Button("自定义") {
                        onCustomizeDock()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)

                    Button("原始(\(dock.rawUSBCount))") {
                        onToggleRaw()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(width: 176, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
        }
    }
}

struct FeatureRowCard: View {
    let feature: DockFeatureNode

    private var iconTint: Color { subtleTint(feature.accent) }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: feature.icon)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(iconTint)
            VStack(alignment: .leading, spacing: 1) {
                Text(feature.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
                if let sub = feature.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            if let badge = feature.badge {
                Text(badge)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        )
    }
}

// MARK: - Recursive Left-Extending USB Node

struct LeftExtendingUSBNodeView: View {
    let node: USBDeviceNode
    let onEjectDisk: (MountedDisk) -> Void

    private var iconName: String {
        if !node.mountedDisks.isEmpty { return "externaldrive.fill" }
        if !node.bsdInterfaces.isEmpty { return "network" }
        if node.isHub { return "point.3.connected.trianglepath.dotted" }
        let lower = node.name.lowercased()
        if lower.contains("mouse") || lower.contains("dragonfly") { return "computermouse.fill" }
        if lower.contains("keyboard") { return "keyboard" }
        if lower.contains("audio") || lower.contains("dac") || lower.contains("mic") { return "headphones" }
        return "cable.connector"
    }

    private var compactTitle: String {
        if node.isHub {
            return node.displayTitle
                .replacingOccurrences(of: "USB3.2 Hub", with: "USB3 Hub")
                .replacingOccurrences(of: "USB2.1 Hub", with: "USB2 Hub")
        }
        return node.displayTitle
    }

    var body: some View {
        LeftBranchContainer(hasChildren: !node.children.isEmpty, spacing: 22, lineOpacity: 0.22) {
            ForEach(node.children) { child in
                LeftExtendingUSBNodeView(node: child, onEjectDisk: onEjectDisk)
                    .treeBranchChild()
            }
        } parent: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: iconName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(node.isHub ? Color.secondary : Color.primary.opacity(0.82))
                    Text(compactTitle)
                        .font(.system(size: node.isHub ? 11 : 11.5, weight: node.isHub ? .regular : .medium))
                        .foregroundStyle(node.isHub ? .secondary : .primary)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(node.speedBadge)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.065), in: Capsule())
                        .foregroundStyle(node.isHighSpeedPlus ? Color.secondary : Color.secondary.opacity(0.8))
                }

                if !node.bsdInterfaces.isEmpty {
                    Text(node.bsdInterfaces.joined(separator: ", "))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                ForEach(node.mountedDisks) { disk in
                    HStack(spacing: 6) {
                        Text(disk.volumeNames.isEmpty ? "/dev/\(disk.wholeDiskBSD)" : disk.volumeNames.joined(separator: ", "))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Button {
                            onEjectDisk(disk)
                        } label: {
                            Label("弹出", systemImage: "eject.fill")
                                .font(.system(size: 9.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, node.isHub ? 4.5 : 5.5)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(node.isHub ? 0.03 : 0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(node.isHub ? 0.08 : 0.11), lineWidth: 0.75)
            )
        }
    }
}

// MARK: - In-Popover Dock Registration Panel

struct DockRegistrationPanel: View {
    @State var draft: DockDraft
    let onCancel: () -> Void
    let onSave: (DockDraft) -> Void

    private let colorChoices = ["blue", "teal", "indigo", "orange", "purple", "green"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("注册拓展坞 · \(draft.portID)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            HStack(spacing: 10) {
                Text("名称")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("例如：Belkin 8-in-1", text: $draft.name)
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 5) {
                    ForEach(colorChoices, id: \.self) { name in
                        Circle()
                            .fill(subtleTint(name))
                            .frame(width: 14, height: 14)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary, lineWidth: draft.accentColor == name ? 1.8 : 0)
                            )
                            .onTapGesture { draft.accentColor = name }
                    }
                }
            }

            Text("确认当前端口下各芯片的角色（「拓展坞本体」折叠进卡片，「外接设备」继续向左展开）：")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(spacing: 6) {
                    ForEach($draft.candidates) { $item in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.title)
                                        .font(.system(size: 12, weight: .medium))
                                    Text(item.speedBadge)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    if let bsd = item.bsdTag {
                                        Text(bsd)
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text("\(item.vendor.isEmpty ? "Unknown" : item.vendor) · \(item.vidPidKey)\(item.isNonRemovable ? " · 硬件标记:内置" : " · 硬件标记:可插拔")")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Picker("", selection: $item.role) {
                                ForEach(DockCandidateRole.allCases, id: \.self) { role in
                                    Text(role.rawValue).tag(role)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 245)
                        }
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.primary.opacity(0.045))
                        )
                    }
                }
            }
            .frame(maxHeight: 240)

            HStack {
                Text("保存后插到任意 USB-C 口都会自动识别并折叠内部 Hub。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("保存注册") {
                    onSave(draft)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
    }
}

// MARK: - Saved Docks Manager Panel

struct DockManagerPanel: View {
    @Bindable var store: PortMapStore
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("已注册的拓展坞")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("返回", action: onClose)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            if store.docks.isEmpty {
                VStack(spacing: 6) {
                    Text("暂无已注册拓展坞")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("插上拓展坞后，在右侧对应端口卡片点击「＋ 注册拓展坞」即可录入。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 130)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(store.docks) { dock in
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(subtleTint(dock.accentColor))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dock.name)
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(dock.signatureKeys.joined(separator: ", "))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    store.deleteDock(dock)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                            }
                            .padding(10)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.primary.opacity(0.045))
                            )
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .padding(16)
    }
}

// MARK: - Subtle Native Palette Helper

private func subtleTint(_ name: String) -> Color {
    switch name {
    case "blue": return .blue
    case "indigo": return .indigo
    case "teal", "cyan": return .teal
    case "orange": return .orange
    case "purple": return .purple
    case "green": return .green
    default: return .blue
    }
}
