import Foundation
import IOKit

final class IOKitPortScanner: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.cosmos.portmap.iokit", qos: .userInitiated)
    private var notifyPort: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var debounceWork: DispatchWorkItem?
    private var onChange: (@Sendable () -> Void)?

    func startMonitoring(onChange: @escaping @Sendable () -> Void) {
        stopMonitoring()
        self.onChange = onChange

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.notifyPort = port
        IONotificationPortSetDispatchQueue(port, queue)

        let classes = [
            "IOUSBHostDevice",
            "IOPortTransportState",
            "IOPortFeaturePowerSource",
            "IOEthernetInterface",
            "IOMedia"
        ]
        let notificationTypes = [kIOMatchedNotification, kIOTerminatedNotification]

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        for className in classes {
            for notifType in notificationTypes {
                guard let matching = IOServiceMatching(className) else { continue }
                var iterator: io_iterator_t = 0
                let kr = IOServiceAddMatchingNotification(
                    port,
                    notifType,
                    matching,
                    { refcon, iter in
                        while case let obj = IOIteratorNext(iter), obj != 0 {
                            IOObjectRelease(obj)
                        }
                        guard let refcon else { return }
                        let scanner = Unmanaged<IOKitPortScanner>.fromOpaque(refcon).takeUnretainedValue()
                        scanner.scheduleChange()
                    },
                    selfPtr,
                    &iterator
                )
                if kr == KERN_SUCCESS {
                    while case let obj = IOIteratorNext(iterator), obj != 0 {
                        IOObjectRelease(obj)
                    }
                    iterators.append(iterator)
                }
            }
        }
    }

    func stopMonitoring() {
        debounceWork?.cancel()
        debounceWork = nil
        for iter in iterators {
            IOObjectRelease(iter)
        }
        iterators.removeAll()
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
    }

    private func scheduleChange() {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onChange?()
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    deinit {
        stopMonitoring()
    }

    // MARK: - Snapshot Scan

    func scanPhysicalPorts() -> [PhysicalPort] {
        let mountTable = readMountTable()
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return [] }
        defer { IOObjectRelease(root) }

        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(root, "IOPort", &iter) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iter) }

        var ports: [PhysicalPort] = []
        while case let entry = IOIteratorNext(iter), entry != 0 {
            defer { IOObjectRelease(entry) }
            if let port = parsePhysicalPort(entry: entry, mountTable: mountTable) {
                ports.append(port)
            }
        }
        return ports
    }

    private func parsePhysicalPort(
        entry: io_registry_entry_t,
        mountTable: [String: [(volume: String, path: String)]]
    ) -> PhysicalPort? {
        let rawName = entryName(entry)
        let props = entryProperties(entry)
        let desc = (props["PortDescription"] as? String) ?? (props["Description"] as? String) ?? rawName

        let kind: PortKind
        let displayName: String
        let portNumber = (props["PortNumber"] as? Int) ?? extractTrailingNumber(desc) ?? 0

        let lower = desc.lowercased()
        if lower.contains("usb-c") || lower.contains("type-c") {
            kind = .usbC
            displayName = "USB-C \(portNumber)"
        } else if lower.contains("magsafe") {
            kind = .magSafe
            displayName = "MagSafe 3"
        } else {
            return nil
        }

        let connectionActive = (props["ConnectionActive"] as? Bool) ?? false
        let plugOrientation = (props["PlugOrientation"] as? Int) ?? 0

        var displayPortActive = false
        var displayPortDetail: String?
        var thunderboltActive = false
        var powerIn: PowerDeliveryInfo?
        var usbRoots: [USBDeviceNode] = []
        var seenRootKeys: Set<String> = []

        var childIter: io_iterator_t = 0
        if IORegistryEntryGetChildIterator(entry, "IOPort", &childIter) == KERN_SUCCESS {
            defer { IOObjectRelease(childIter) }
            while case let child = IOIteratorNext(childIter), child != 0 {
                defer { IOObjectRelease(child) }
                let childName = entryName(child)
                let childClass = entryClass(child)

                if childName == "DisplayPort" || childClass.contains("DisplayPort") {
                    let dpProps = entryProperties(child)
                    let active = (dpProps["Active"] as? Bool) ?? false
                    let sinkCount = (dpProps["SinkCount"] as? Int) ?? 0
                    let laneCount = (dpProps["LaneCount"] as? Int) ?? 0
                    let linkRate = (dpProps["LinkRateDescription"] as? String) ?? ""
                    if active || sinkCount > 0 || laneCount > 0 {
                        displayPortActive = true
                        var parts: [String] = []
                        if laneCount > 0 { parts.append("\(laneCount) Lanes") }
                        if !linkRate.isEmpty && linkRate != "No Link" { parts.append(linkRate) }
                        displayPortDetail = parts.isEmpty ? "DP Alt Mode" : parts.joined(separator: " · ")
                    }
                } else if childName == "CIO" || childClass.contains("CIO") || childClass.contains("Thunderbolt") {
                    let tbProps = entryProperties(child)
                    let active = (tbProps["Active"] as? Bool) ?? true
                    if active {
                        thunderboltActive = true
                    }
                } else if childName == "Power In" || childClass.contains("PowerIn") {
                    if let pd = parsePowerIn(child) {
                        powerIn = pd
                    }
                } else if childName == "USB3" || childName == "USB2" || childClass.contains("USB") {
                    let devices = parseDirectUSBChildren(in: child, mountTable: mountTable)
                    for dev in devices {
                        if seenRootKeys.insert(dev.id).inserted {
                            usbRoots.append(dev)
                        }
                    }
                }
            }
        }

        return PhysicalPort(
            id: desc,
            displayName: displayName,
            portKind: kind,
            portNumber: portNumber,
            connectionActive: connectionActive,
            plugOrientation: plugOrientation,
            displayPortActive: displayPortActive,
            displayPortDetail: displayPortDetail,
            thunderboltActive: thunderboltActive,
            powerIn: powerIn,
            usbRoots: usbRoots.sorted { $0.speedCode > $1.speedCode }
        )
    }

    private func parsePowerIn(_ powerInEntry: io_registry_entry_t) -> PowerDeliveryInfo? {
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(powerInEntry, "IOPort", &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        while case let src = IOIteratorNext(iter), src != 0 {
            defer { IOObjectRelease(src) }
            let props = entryProperties(src)
            if let winning = props["WinningPowerSourceOption"] as? [String: Any] {
                let maxPowerMW = (winning["Max Power (mW)"] as? Double)
                    ?? Double((winning["Max Power (mW)"] as? Int) ?? 0)
                let voltageMV = (winning["Voltage (mV)"] as? Double)
                    ?? Double((winning["Voltage (mV)"] as? Int) ?? 0)
                let currentMA = (winning["Max Current (mA)"] as? Double)
                    ?? Double((winning["Max Current (mA)"] as? Int) ?? 0)
                let name = (props["PowerSourceName"] as? String) ?? entryName(src)
                if maxPowerMW > 0 {
                    return PowerDeliveryInfo(
                        sourceName: name,
                        watts: maxPowerMW / 1000.0,
                        voltageV: voltageMV / 1000.0,
                        currentA: currentMA / 1000.0
                    )
                }
            }
        }
        return nil
    }

    private func parseDirectUSBChildren(
        in transportEntry: io_registry_entry_t,
        mountTable: [String: [(volume: String, path: String)]]
    ) -> [USBDeviceNode] {
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(transportEntry, "IOPort", &iter) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iter) }

        var nodes: [USBDeviceNode] = []
        while case let usbEntry = IOIteratorNext(iter), usbEntry != 0 {
            defer { IOObjectRelease(usbEntry) }
            if entryClass(usbEntry).contains("USBHostDevice") || entryProperties(usbEntry)["idVendor"] != nil {
                if let node = buildUSBTree(from: usbEntry, mountTable: mountTable, depth: 0) {
                    nodes.append(node)
                }
            }
        }
        return nodes
    }

    private func buildUSBTree(
        from usbEntry: io_registry_entry_t,
        mountTable: [String: [(volume: String, path: String)]],
        depth: Int
    ) -> USBDeviceNode? {
        guard depth < 8 else { return nil }
        let props = entryProperties(usbEntry)

        let rawName = entryName(usbEntry)
        let productName = (props["USB Product Name"] as? String)
            ?? (props["kUSBProductString"] as? String)
            ?? rawName.components(separatedBy: "@").first
            ?? rawName
        let vendorName = (props["USB Vendor Name"] as? String)
            ?? (props["kUSBVendorString"] as? String)
        let vendorID = (props["idVendor"] as? Int) ?? 0
        let productID = (props["idProduct"] as? Int) ?? 0
        let locationID = UInt32((props["locationID"] as? Int) ?? 0)
        let speedCode = (props["Device Speed"] as? Int) ?? 0
        let deviceClass = (props["bDeviceClass"] as? Int) ?? 0

        var regID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(usbEntry, &regID)

        // Recurse children in IOUSB plane
        var children: [USBDeviceNode] = []
        var usbChildIter: io_iterator_t = 0
        if IORegistryEntryGetChildIterator(usbEntry, "IOUSB", &usbChildIter) == KERN_SUCCESS {
            defer { IOObjectRelease(usbChildIter) }
            while case let child = IOIteratorNext(usbChildIter), child != 0 {
                defer { IOObjectRelease(child) }
                if let childNode = buildUSBTree(from: child, mountTable: mountTable, depth: depth + 1) {
                    children.append(childNode)
                }
            }
        }

        // Inspect IOService subtree (without descending into child IOUSBHostDevice) for BSD interfaces & disks
        var interfaces: Set<String> = []
        var wholeDisks: Set<String> = []
        collectBSDArtifacts(entry: usbEntry, isRoot: true, depth: 0, interfaces: &interfaces, wholeDisks: &wholeDisks)

        let mountedDisks: [MountedDisk] = wholeDisks.sorted().map { whole in
            let mounts = mountTable[whole] ?? []
            return MountedDisk(
                id: whole,
                wholeDiskBSD: whole,
                volumeNames: mounts.map(\.volume),
                mountPaths: mounts.map(\.path)
            )
        }

        let isHub = deviceClass == 9
            || productName.localizedCaseInsensitiveContains("hub")
            || !children.isEmpty
        let isBillboard = deviceClass == 17
        let isNonRemovable = readParentHubPortNonRemovable(usbEntry)

        return USBDeviceNode(
            id: "\(regID)-\(locationID)",
            name: productName,
            vendorName: vendorName,
            vendorID: vendorID,
            productID: productID,
            locationID: locationID,
            speedCode: speedCode,
            deviceClass: deviceClass,
            isHub: isHub,
            isBillboard: isBillboard,
            isNonRemovable: isNonRemovable,
            bsdInterfaces: interfaces.sorted(),
            mountedDisks: mountedDisks,
            children: children.sorted { $0.speedCode > $1.speedCode }
        )
    }

    /// Reads the parent USB Hub port's `usb-port-type` property in the `IOService` plane.
    /// Value `1` (<01000000>) indicates a non-removable (internally soldered) port on a USB hub/dock.
    private func readParentHubPortNonRemovable(_ usbEntry: io_registry_entry_t) -> Bool {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(usbEntry, "IOService", &parent) == KERN_SUCCESS, parent != 0 else {
            return false
        }
        defer { IOObjectRelease(parent) }

        let parentClass = entryClass(parent)
        guard parentClass.contains("HubPort") else {
            return false
        }

        let props = entryProperties(parent)
        if let data = props["usb-port-type"] as? Data, let firstByte = data.first {
            return firstByte == 1
        }
        if let num = props["usb-port-type"] as? Int {
            return num == 1
        }
        return false
    }

    private func collectBSDArtifacts(
        entry: io_registry_entry_t,
        isRoot: Bool,
        depth: Int,
        interfaces: inout Set<String>,
        wholeDisks: inout Set<String>
    ) {
        guard depth < 12 else { return }
        let cls = entryClass(entry)
        if !isRoot && cls.contains("IOUSBHostDevice") {
            return
        }

        if cls.contains("IOEthernetInterface") || cls.contains("IONetworkInterface") {
            let props = entryProperties(entry)
            if let bsd = props["BSD Name"] as? String, !bsd.isEmpty {
                interfaces.insert(bsd)
            }
        } else if cls == "IOMedia" {
            let props = entryProperties(entry)
            if let bsd = props["BSD Name"] as? String, !bsd.isEmpty {
                let isWhole = (props["Whole"] as? Bool) ?? false
                if isWhole {
                    wholeDisks.insert(bsd)
                } else if let base = stripPartitionSuffix(bsd) {
                    wholeDisks.insert(base)
                }
            }
        }

        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, "IOService", &iter) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(iter) }

        while case let child = IOIteratorNext(iter), child != 0 {
            defer { IOObjectRelease(child) }
            collectBSDArtifacts(
                entry: child,
                isRoot: false,
                depth: depth + 1,
                interfaces: &interfaces,
                wholeDisks: &wholeDisks
            )
        }
    }

    // MARK: - Helpers

    private func readMountTable() -> [String: [(volume: String, path: String)]] {
        var result: [String: [(volume: String, path: String)]] = [:]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey],
            options: [.skipHiddenVolumes]
        ) ?? []

        for url in urls {
            var statBuf = statfs()
            let path = url.path
            guard statfs(path, &statBuf) == 0 else { continue }
            let devPath = withUnsafePointer(to: &statBuf.f_mntfromname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            guard devPath.hasPrefix("/dev/disk") else { continue }
            let bsd = String(devPath.dropFirst("/dev/".count))
            let whole = stripPartitionSuffix(bsd) ?? bsd
            let volName = (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? url.lastPathComponent
            result[whole, default: []].append((volume: volName, path: path))
        }
        return result
    }

    private func stripPartitionSuffix(_ bsd: String) -> String? {
        // e.g. "disk4s1" -> "disk4"
        guard bsd.hasPrefix("disk") else { return nil }
        let rest = bsd.dropFirst(4)
        let digits = rest.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return "disk" + digits
    }

    private func entryName(_ entry: io_registry_entry_t) -> String {
        var buf = [CChar](repeating: 0, count: 128)
        let kr = IORegistryEntryGetName(entry, &buf)
        guard kr == KERN_SUCCESS else { return "" }
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func entryClass(_ entry: io_registry_entry_t) -> String {
        if let cf = IOObjectCopyClass(entry)?.takeRetainedValue() {
            return cf as String
        }
        return ""
    }

    private func entryProperties(_ entry: io_registry_entry_t) -> [String: Any] {
        var unmanaged: Unmanaged<CFMutableDictionary>?
        let kr = IORegistryEntryCreateCFProperties(entry, &unmanaged, kCFAllocatorDefault, 0)
        guard kr == KERN_SUCCESS, let dict = unmanaged?.takeRetainedValue() as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private func extractTrailingNumber(_ text: String) -> Int? {
        if let at = text.lastIndex(of: "@") {
            let suffix = text[text.index(after: at)...]
            return Int(suffix)
        }
        return nil
    }

    // MARK: - Eject Disk Helper

    static func ejectDisk(wholeDiskBSD: String) async -> (Bool, String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
                proc.arguments = ["eject", "/dev/\(wholeDiskBSD)"]
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let ok = proc.terminationStatus == 0
                    let data = (ok ? outPipe : errPipe).fileHandleForReading.readDataToEndOfFile()
                    let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(returning: (ok, msg))
                } catch {
                    continuation.resume(returning: (false, error.localizedDescription))
                }
            }
        }
    }
}
