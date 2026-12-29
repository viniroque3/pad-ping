import SwiftUI
import AppKit
import IOKit
import IOKit.hid
import GameController
import ServiceManagement
import Combine

// MARK: - Models

enum AppTheme: String, CaseIterable, Identifiable {
    case auto = "auto"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .light: return "White"
        case .dark: return "Black"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .auto: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .auto: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    var backgroundColor: Color {
        switch self {
        case .auto: return .clear
        case .light: return .white
        case .dark: return Color(red: 0.07, green: 0.07, blue: 0.08)
        }
    }
}

enum ConnectionType: String {
    case bluetooth = "Bluetooth"
    case wirelessDongle = "Wireless adapter"
    case wired = "Wired"

    var icon: String {
        switch self {
        case .bluetooth: return "dot.radiowaves.left.and.right"
        case .wirelessDongle: return "wifi"
        case .wired: return "cable.connector"
        }
    }
}

enum SignalQuality: String {
    case excellent = "Excellent"
    case good = "Good"
    case fair = "Fair"
    case weak = "Weak"
    case connected = "Connected"
    case unknown = "—"

    var color: Color {
        switch self {
        case .excellent, .good: return Color(red: 0.10, green: 0.78, blue: 0.36)
        case .fair: return Color(red: 0.95, green: 0.58, blue: 0.04)
        case .weak: return Color(red: 0.95, green: 0.22, blue: 0.22)
        case .connected: return .primary.opacity(0.78)
        case .unknown: return .primary.opacity(0.6)
        }
    }

    static func from(rssi: Int) -> SignalQuality {
        if rssi >= 0 || rssi <= -120 { return .unknown }
        if rssi >= -55 { return .excellent }
        if rssi >= -68 { return .good }
        if rssi >= -78 { return .fair }
        return .weak
    }

    static func fromLinkMetrics(avgMs: Double, jitterMs: Double, peakMs: Double) -> SignalQuality {
        if avgMs <= 12 && jitterMs <= 3.5 && peakMs <= 28 { return .excellent }
        if avgMs <= 18 && jitterMs <= 7.0 { return .good }
        if avgMs <= 28 && jitterMs <= 14.0 { return .fair }
        return .weak
    }
}

enum HealthLevel {
    case good
    case warning
    case bad
    case idle

    var nsColor: NSColor {
        switch self {
        case .good: return NSColor(calibratedRed: 0.10, green: 0.78, blue: 0.36, alpha: 1.0)
        case .warning: return NSColor(calibratedRed: 0.95, green: 0.58, blue: 0.04, alpha: 1.0)
        case .bad: return NSColor(calibratedRed: 0.95, green: 0.22, blue: 0.22, alpha: 1.0)
        case .idle: return .labelColor.withAlphaComponent(0.65)
        }
    }

    var color: Color {
        switch self {
        case .good: return Color(red: 0.10, green: 0.78, blue: 0.36)
        case .warning: return Color(red: 0.95, green: 0.58, blue: 0.04)
        case .bad: return Color(red: 0.95, green: 0.22, blue: 0.22)
        case .idle: return .primary.opacity(0.65)
        }
    }

    var label: String {
        switch self {
        case .good: return "Stable"
        case .warning: return "Fluctuating"
        case .bad: return "High delay"
        case .idle: return "Idle"
        }
    }
}

struct ControllerMetrics: Identifiable {
    let id: String
    var name: String
    var connectionType: ConnectionType = .bluetooth
    var averageMs: Double?
    var peakMs: Double?
    var jitterMs: Double?
    var packetsPerSecond: Int?
    var batteryPercent: Int?
    var isCharging: Bool = false
    var signalQuality: SignalQuality = .unknown
    var history: [Double] = Array(repeating: 0, count: 30)
    var lastPacketTime: TimeInterval = 0

    var isIdle: Bool {
        Date.timeIntervalSinceReferenceDate - lastPacketTime > 2.0
    }

    var health: HealthLevel {
        guard let avg = averageMs, !isIdle else {
            if connectionType == .bluetooth && signalQuality == .weak { return .bad }
            return .idle
        }
        let jitter = jitterMs ?? 0
        if avg > 30 || jitter > 15 || (connectionType == .bluetooth && signalQuality == .weak) {
            return .bad
        }
        if avg > 16 || jitter > 6 || (connectionType == .bluetooth && signalQuality == .fair) {
            return .warning
        }
        return .good
    }

    var isLowBattery: Bool {
        guard let pct = batteryPercent, !isCharging else { return false }
        return pct <= 20
    }
}

// MARK: - Monitor

private final class HIDReportContext {
    let id: String
    let vendorID: Int
    let onPacket: (String, TimeInterval) -> Void
    let onBattery: (String, Int, Bool) -> Void
    var buffer = [UInt8](repeating: 0, count: 256)

    init(
        id: String,
        vendorID: Int,
        onPacket: @escaping (String, TimeInterval) -> Void,
        onBattery: @escaping (String, Int, Bool) -> Void
    ) {
        self.id = id
        self.vendorID = vendorID
        self.onPacket = onPacket
        self.onBattery = onBattery
    }
}

@MainActor
final class ControllerMonitor: ObservableObject {
    @Published var controllers: [ControllerMetrics] = []
    @Published var selectedControllerID: String?
    @Published var launchAtLogin: Bool = false
    @Published var theme: AppTheme = .auto {
        didSet {
            UserDefaults.standard.set(theme.rawValue, forKey: "padping.theme")
        }
    }

    private var hidManager: IOHIDManager?
    private var deviceContexts: [IOHIDDevice: HIDReportContext] = [:]
    private var deviceIDs: [IOHIDDevice: String] = [:]
    private var recentDeltas: [String: [Double]] = [:]
    private var lastTimestamps: [String: TimeInterval] = [:]
    private var gcControllerIDs: [ObjectIdentifier: String] = [:]
    private var timer: Timer?

    var primaryController: ControllerMetrics? {
        if let id = selectedControllerID, let found = controllers.first(where: { $0.id == id }) {
            return found
        }
        return controllers.first
    }

    init() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
        if let saved = UserDefaults.standard.string(forKey: "padping.theme"),
           let parsed = AppTheme(rawValue: saved) {
            theme = parsed
        }
        GCController.shouldMonitorBackgroundEvents = true
        setupHIDManager()
        setupGameControllerObservers()
        startPollingTimer()
    }

    func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }

    private func setupGameControllerObservers() {
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let ctrl = note.object as? GCController else { return }
            Task { @MainActor in
                self?.handleGCControllerConnected(ctrl)
            }
        }
        NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let ctrl = note.object as? GCController else { return }
            Task { @MainActor in
                self?.handleGCControllerDisconnected(ctrl)
            }
        }
        for ctrl in GCController.controllers() {
            handleGCControllerConnected(ctrl)
        }
    }

    private func detectConnectionType(transport: String, product: String, manufacturer: String) -> ConnectionType {
        let t = transport.lowercased()
        let combined = "\(product) \(manufacturer)".lowercased()
        if t.contains("bluetooth") {
            return .bluetooth
        }
        let dongleHints = ["dongle", "receiver", "adapter", "wireless", "2.4g", "2.4 ghz", "rf ", "unifying", "lightspeed", "slipstream"]
        if dongleHints.contains(where: { combined.contains($0) }) {
            return .wirelessDongle
        }
        return .wired
    }

    private func handleGCControllerConnected(_ ctrl: GCController) {
        let name = (ctrl.vendorName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Controller"
        if controllers.contains(where: { $0.name.localizedCaseInsensitiveContains(name) || name.localizedCaseInsensitiveContains($0.name) }) {
            updateBluetoothAndBattery()
            return
        }

        let key = ObjectIdentifier(ctrl)
        let id = "gc-\(key.hashValue)"
        gcControllerIDs[key] = id

        let connType: ConnectionType
        let lower = name.lowercased()
        if lower.contains("dongle") || lower.contains("receiver") || lower.contains("wireless") || lower.contains("adapter") || lower.contains("2.4g") {
            connType = .wirelessDongle
        } else if ctrl.battery != nil {
            connType = .bluetooth
        } else {
            connType = .wired
        }

        controllers.append(ControllerMetrics(id: id, name: name, connectionType: connType))
        if selectedControllerID == nil {
            selectedControllerID = id
        }

        ctrl.extendedGamepad?.valueChangedHandler = { [weak self] _, _ in
            let now = Date.timeIntervalSinceReferenceDate
            Task { @MainActor in
                self?.recordPacket(for: id, at: now)
            }
        }
        updateBluetoothAndBattery()
    }

    private func handleGCControllerDisconnected(_ ctrl: GCController) {
        let key = ObjectIdentifier(ctrl)
        guard let id = gcControllerIDs.removeValue(forKey: key) else { return }
        recentDeltas.removeValue(forKey: id)
        lastTimestamps.removeValue(forKey: id)
        controllers.removeAll { $0.id == id }
        if selectedControllerID == id {
            selectedControllerID = controllers.first?.id
        }
    }

    private func setupHIDManager() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [
            [kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey as String: kHIDUsage_GD_GamePad],
            [kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Joystick],
            [kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey as String: kHIDUsage_GD_MultiAxisController]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matches as CFArray)

        let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()

        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            let monitor = Unmanaged<ControllerMonitor>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                monitor.handleDeviceConnected(device)
            }
        }, unmanagedSelf)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context else { return }
            let monitor = Unmanaged<ControllerMonitor>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in
                monitor.handleDeviceDisconnected(device)
            }
        }, unmanagedSelf)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = manager

        if let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
            for device in devices {
                handleDeviceConnected(device)
            }
        }
    }

    private func handleDeviceConnected(_ device: IOHIDDevice) {
        if deviceIDs[device] != nil { return }

        let product = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let manufacturer = (IOHIDDeviceGetProperty(device, kIOHIDManufacturerKey as CFString) as? String) ?? ""
        let transport = (IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String) ?? ""
        let name = (product?.isEmpty == false) ? product! : "Controller"
        let connType = detectConnectionType(transport: transport, product: name, manufacturer: manufacturer)
        let serial = (IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String) ?? ""
        let vendorID = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int) ?? 0
        let location = (IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int) ?? Int(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        let id = serial.isEmpty ? "\(name)-\(location)" : serial

        deviceIDs[device] = id

        let ctx = HIDReportContext(
            id: id,
            vendorID: vendorID,
            onPacket: { [weak self] devID, now in
                Task { @MainActor in
                    self?.recordPacket(for: devID, at: now)
                }
            },
            onBattery: { [weak self] devID, percent, charging in
                Task { @MainActor in
                    self?.recordBattery(for: devID, percent: percent, charging: charging)
                }
            }
        )
        deviceContexts[device] = ctx

        let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()
        ctx.buffer.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            IOHIDDeviceRegisterInputReportCallback(
                device,
                base,
                buf.count,
                { context, _, _, _, reportID, report, reportLength in
                    guard let context else { return }
                    let reportCtx = Unmanaged<HIDReportContext>.fromOpaque(context).takeUnretainedValue()

                    // Xbox Bluetooth battery input report (Report ID 0x04)
                    if reportCtx.vendorID == 0x045E && reportID == 0x04 && reportLength >= 2 {
                        let statusByte = report[1]
                        let levelBits = Int(statusByte & 0x03)
                        let levels = [5, 33, 66, 100]
                        let charging = (statusByte & 0x10) != 0
                        reportCtx.onBattery(reportCtx.id, levels[levelBits], charging)
                        return
                    }

                    let now = Date.timeIntervalSinceReferenceDate
                    reportCtx.onPacket(reportCtx.id, now)
                },
                ctxPtr
            )
        }

        // Also listen for standard HID BatteryStrength element (UsagePage 0x06, Usage 0x20)
        IOHIDDeviceRegisterInputValueCallback(device, { context, _, _, value in
            guard let context else { return }
            let element = IOHIDValueGetElement(value)
            if IOHIDElementGetUsagePage(element) == 0x06 && IOHIDElementGetUsage(element) == 0x20 {
                let raw = IOHIDValueGetIntegerValue(value)
                let minV = IOHIDElementGetLogicalMin(element)
                let maxV = IOHIDElementGetLogicalMax(element)
                let reportCtx = Unmanaged<HIDReportContext>.fromOpaque(context).takeUnretainedValue()
                if maxV > minV {
                    let pct: Int
                    if reportCtx.vendorID == 0x045E && raw >= 0 {
                        let levels = [5, 33, 66, 100]
                        pct = levels[Int(raw & 0x03)]
                        let charging = (raw & 0x10) != 0
                        reportCtx.onBattery(reportCtx.id, pct, charging)
                    } else {
                        pct = Int(round(Double(raw - minV) * 100.0 / Double(maxV - minV)))
                        if pct >= 0 && pct <= 100 {
                            reportCtx.onBattery(reportCtx.id, pct, false)
                        }
                    }
                }
            }
        }, ctxPtr)

        var initialBattery: Int? = nil
        if let pct = IOHIDDeviceGetProperty(device, "BatteryPercent" as CFString) as? Int, pct >= 0 && pct <= 100 {
            initialBattery = pct
        }

        if !controllers.contains(where: { $0.id == id }) {
            controllers.append(
                ControllerMetrics(
                    id: id,
                    name: name,
                    connectionType: connType,
                    batteryPercent: initialBattery,
                    signalQuality: connType == .bluetooth ? .connected : .unknown
                )
            )
        }
        if selectedControllerID == nil {
            selectedControllerID = id
        }
        updateBluetoothAndBattery()
    }

    private func handleDeviceDisconnected(_ device: IOHIDDevice) {
        guard let id = deviceIDs.removeValue(forKey: device) else { return }
        deviceContexts.removeValue(forKey: device)
        recentDeltas.removeValue(forKey: id)
        lastTimestamps.removeValue(forKey: id)
        controllers.removeAll { $0.id == id }
        if selectedControllerID == id {
            selectedControllerID = controllers.first?.id
        }
    }

    private func recordBattery(for id: String, percent: Int, charging: Bool) {
        guard percent >= 0 && percent <= 100 else { return }
        if let idx = controllers.firstIndex(where: { $0.id == id }) {
            controllers[idx].batteryPercent = percent
            controllers[idx].isCharging = charging
        }
    }

    private func recordPacket(for id: String, at now: TimeInterval) {
        if let prev = lastTimestamps[id] {
            let deltaMs = (now - prev) * 1000.0
            if deltaMs >= 0.2 && deltaMs <= 250.0 {
                var arr = recentDeltas[id] ?? []
                arr.append(deltaMs)
                if arr.count > 120 {
                    arr.removeFirst(arr.count - 120)
                }
                recentDeltas[id] = arr
            }
        }
        lastTimestamps[id] = now

        if let idx = controllers.firstIndex(where: { $0.id == id }) {
            controllers[idx].lastPacketTime = now
        }
    }

    private func startPollingTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickSecond()
            }
        }
    }

    private func tickSecond() {
        for idx in controllers.indices {
            let id = controllers[idx].id
            let deltas = recentDeltas[id] ?? []
            if !deltas.isEmpty && !controllers[idx].isIdle {
                let avg = deltas.reduce(0, +) / Double(deltas.count)
                let peak = deltas.max() ?? avg
                let meanDev = deltas.map { abs($0 - avg) }.reduce(0, +) / Double(deltas.count)
                let hz = avg > 0 ? Int(round(1000.0 / avg)) : nil

                controllers[idx].averageMs = avg
                controllers[idx].peakMs = peak
                controllers[idx].jitterMs = meanDev
                controllers[idx].packetsPerSecond = hz

                var hist = controllers[idx].history
                hist.append(avg)
                if hist.count > 30 { hist.removeFirst(hist.count - 30) }
                controllers[idx].history = hist

                if deltas.count > 30 {
                    recentDeltas[id] = Array(deltas.suffix(30))
                }
            } else {
                var hist = controllers[idx].history
                hist.append(0)
                if hist.count > 30 { hist.removeFirst(hist.count - 30) }
                controllers[idx].history = hist
                recentDeltas[id] = []
            }
        }

        updateBluetoothAndBattery()
    }

    private func updateBluetoothAndBattery() {
        let gcControllers = GCController.controllers()

        for idx in controllers.indices {
            let name = controllers[idx].name.lowercased()

            if controllers[idx].connectionType == .bluetooth {
                if let avg = controllers[idx].averageMs, !controllers[idx].isIdle {
                    controllers[idx].signalQuality = SignalQuality.fromLinkMetrics(
                        avgMs: avg,
                        jitterMs: controllers[idx].jitterMs ?? 0,
                        peakMs: controllers[idx].peakMs ?? avg
                    )
                } else {
                    controllers[idx].signalQuality = .connected
                }
            } else {
                controllers[idx].signalQuality = .unknown
            }

            // Refresh HID BatteryPercent property if available
            if let hidDev = deviceIDs.first(where: { $0.value == controllers[idx].id })?.key,
               let pct = IOHIDDeviceGetProperty(hidDev, "BatteryPercent" as CFString) as? Int,
               pct >= 0 && pct <= 100 {
                controllers[idx].batteryPercent = pct
            }

            if let gc = gcControllers.first(where: { ctrl in
                let vendor = (ctrl.vendorName ?? "").lowercased()
                return !vendor.isEmpty && (vendor.contains(name) || name.contains(vendor))
            }) ?? (controllers.count == 1 ? gcControllers.first : nil) {
                if let battery = gc.battery, battery.batteryState != .unknown {
                    let level = Int(round(battery.batteryLevel * 100))
                    if level > 0 || battery.batteryState == .charging || battery.batteryState == .full {
                        controllers[idx].batteryPercent = min(max(level, 0), 100)
                    }
                    controllers[idx].isCharging = (battery.batteryState == .charging)
                }
            }
        }
    }
}

// MARK: - Mini Graph View

struct StabilityGraphView: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let maxVal = max(values.max() ?? 20, 20)
            let width = geo.size.width
            let height = geo.size.height
            let count = max(values.count - 1, 1)

            ZStack(alignment: .topTrailing) {
                Path { path in
                    for (i, val) in values.enumerated() {
                        let x = width * CGFloat(i) / CGFloat(count)
                        let normalized = min(max(val / maxVal, 0), 1)
                        let y = height - (height * 0.82 * CGFloat(normalized)) - 3
                        if i == 0 {
                            path.move(to: CGPoint(x: x, y: height))
                            path.addLine(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                    path.addLine(to: CGPoint(x: width, y: height))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [tint.opacity(0.24), tint.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                Path { path in
                    for (i, val) in values.enumerated() {
                        let x = width * CGFloat(i) / CGFloat(count)
                        let normalized = min(max(val / maxVal, 0), 1)
                        let y = height - (height * 0.82 * CGFloat(normalized)) - 3
                        if i == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))

                Text("Last 30s")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.55))
                    .padding(.top, 2)
                    .padding(.trailing, 2)
            }
        }
        .frame(height: 54)
        .background(Color.clear)
    }
}

// MARK: - Popover View

struct PopoverView: View {
    @ObservedObject var monitor: ControllerMonitor
    let onQuit: () -> Void
    @State private var showSettings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "gamecontroller")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(monitor.primaryController?.health.color ?? .primary.opacity(0.75))
                Text("PadPing")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if let primary = monitor.primaryController {
                    Text(primary.health.label)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(primary.health.color.opacity(0.22))
                        .overlay(
                            Capsule().stroke(primary.health.color.opacity(0.55), lineWidth: 1)
                        )
                        .foregroundStyle(primary.health.color)
                        .clipShape(Capsule())
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showSettings.toggle()
                    }
                } label: {
                    Image(systemName: showSettings ? "gearshape.fill" : "gearshape")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(showSettings ? Color.primary : Color.primary.opacity(0.7))
                        .frame(width: 24, height: 24)
                        .background(showSettings ? Color.primary.opacity(0.12) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("Settings")
            }

            if showSettings {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Appearance")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary.opacity(0.75))
                        Spacer()
                        HStack(spacing: 4) {
                            ForEach(AppTheme.allCases) { option in
                                let active = monitor.theme == option
                                Button {
                                    monitor.theme = option
                                } label: {
                                    Text(option.label)
                                        .font(.caption2.weight(active ? .semibold : .medium))
                                        .foregroundStyle(active ? Color.primary : Color.primary.opacity(0.55))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(active ? Color.primary.opacity(0.14) : Color.clear)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    HStack {
                        Text("Launch at login")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary.opacity(0.75))
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { monitor.launchAtLogin },
                            set: { monitor.toggleLaunchAtLogin($0) }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .labelsHidden()
                    }
                }
                .padding(.vertical, 2)
                Divider()
                    .opacity(0.4)
            }

            Divider()
                .opacity(0.5)

            if monitor.controllers.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "antenna.radiowaves.left.and.right.slash")
                        .font(.title2)
                        .foregroundStyle(.primary.opacity(0.65))
                    Text("No controller connected")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("Connect a controller via Bluetooth, wireless adapter, or cable to monitor response time.")
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.72))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                if let primary = monitor.primaryController {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if let avg = primary.averageMs, !primary.isIdle {
                                Text(String(format: "%.0f ms", avg))
                                    .font(.system(size: 30, weight: .bold, design: .rounded))
                                    .foregroundStyle(primary.health.color)
                                if let hz = primary.packetsPerSecond {
                                    Text("\(hz) Hz")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary.opacity(0.75))
                                }
                            } else {
                                Text("Idle")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.primary.opacity(0.7))
                            }
                            Spacer()
                        }

                        if primary.isIdle {
                            Text("Move a stick or press a button to measure.")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.primary.opacity(0.6))
                        }

                        StabilityGraphView(values: primary.history, tint: primary.health.color)

                        HStack(spacing: 14) {
                            if primary.connectionType == .bluetooth {
                                Label(
                                    "Signal: \(primary.signalQuality.rawValue)",
                                    systemImage: primary.connectionType.icon
                                )
                                .font(.caption.weight(.medium))
                                .foregroundStyle(primary.signalQuality.color)
                            } else {
                                Label(
                                    primary.connectionType.rawValue,
                                    systemImage: primary.connectionType.icon
                                )
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary.opacity(0.82))
                            }

                            Spacer()

                            if let bat = primary.batteryPercent {
                                Label(
                                    primary.isCharging ? "\(bat)% (charging)" : "\(bat)%",
                                    systemImage: batteryIcon(for: bat, charging: primary.isCharging)
                                )
                                .font(.caption.weight(.medium))
                                .foregroundStyle(primary.isLowBattery ? Color(red: 0.95, green: 0.22, blue: 0.22) : .primary.opacity(0.82))
                            }
                        }

                        if primary.isLowBattery {
                            HStack(spacing: 6) {
                                Image(systemName: "battery.25percent")
                                    .foregroundStyle(Color(red: 0.95, green: 0.22, blue: 0.22))
                                Text("Low battery — plug in your controller.")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color(red: 0.95, green: 0.22, blue: 0.22))
                            }
                            .padding(7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(red: 0.95, green: 0.22, blue: 0.22).opacity(0.16))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(Color(red: 0.95, green: 0.22, blue: 0.22).opacity(0.45), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        }
                    }
                }

                if monitor.controllers.count > 1 {
                    Divider()
                        .opacity(0.5)
                    Text("Connected controllers (\(monitor.controllers.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.75))
                    VStack(spacing: 5) {
                        ForEach(monitor.controllers) { ctrl in
                            let isSelected = ctrl.id == monitor.primaryController?.id
                            Button {
                                monitor.selectedControllerID = ctrl.id
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(ctrl.health.color)
                                        .frame(width: 8, height: 8)
                                    Text(ctrl.name)
                                        .font(.caption.weight(isSelected ? .semibold : .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Image(systemName: ctrl.connectionType.icon)
                                        .font(.caption2)
                                        .foregroundStyle(.primary.opacity(0.6))
                                    Spacer()
                                    if let bat = ctrl.batteryPercent {
                                        Text("\(bat)%")
                                            .font(.caption2.monospacedDigit().weight(.medium))
                                            .foregroundStyle(ctrl.isLowBattery ? Color(red: 0.95, green: 0.22, blue: 0.22) : .primary.opacity(0.65))
                                    }
                                    if let ms = ctrl.averageMs, !ctrl.isIdle {
                                        Text(String(format: "%.0f ms", ms))
                                            .font(.caption.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(ctrl.health.color)
                                    } else {
                                        Text("—")
                                            .font(.caption)
                                            .foregroundStyle(.primary.opacity(0.5))
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7)
                                        .fill(isSelected ? Color.primary.opacity(0.12) : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(isSelected ? Color.primary.opacity(0.22) : Color.clear, lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Divider()
                .opacity(0.5)

            HStack {
                Text(monitor.theme == .auto ? "Liquid Glass" : "\(monitor.theme.label) theme")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary.opacity(0.5))

                Spacer()

                Button("Quit") {
                    onQuit()
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary.opacity(0.75))
            }
        }
        .padding(14)
        .frame(width: 296)
        .background(monitor.theme.backgroundColor)
        .preferredColorScheme(monitor.theme.colorScheme)
    }

    private func batteryIcon(for percent: Int, charging: Bool) -> String {
        if charging { return "battery.100percent.bolt" }
        if percent > 75 { return "battery.100percent" }
        if percent > 50 { return "battery.75percent" }
        if percent > 25 { return "battery.50percent" }
        return "battery.25percent"
    }
}

// MARK: - App Delegate (Menu Bar Only)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var monitor: ControllerMonitor!
    private var cancellable: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        monitor = ControllerMonitor()
        popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: PopoverView(monitor: monitor) {
                NSApp.terminate(nil)
            }
        )

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
        }

        cancellable = monitor.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in
                self?.popover.appearance = self?.monitor.theme.nsAppearance
                self?.updateStatusButton()
            }
        }
        popover.appearance = monitor.theme.nsAppearance
        updateStatusButton()
    }

    private func makeStatusBarIcon(connection: ConnectionType, color: NSColor) -> NSImage? {
        let padConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(.init(paletteColors: [color]))
        let connConfig = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)
            .applying(.init(paletteColors: [color.withAlphaComponent(0.85)]))

        guard let padImg = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: "Controller")?
                .withSymbolConfiguration(padConfig),
              let connImg = NSImage(systemSymbolName: connection.icon, accessibilityDescription: connection.rawValue)?
                .withSymbolConfiguration(connConfig) else {
            return nil
        }

        let gap: CGFloat = 2.5
        let totalWidth = padImg.size.width + gap + connImg.size.width
        let totalHeight = max(padImg.size.height, connImg.size.height)

        let combined = NSImage(size: NSSize(width: totalWidth, height: totalHeight), flipped: false) { _ in
            let padY = (totalHeight - padImg.size.height) / 2.0
            let connY = (totalHeight - connImg.size.height) / 2.0
            padImg.draw(in: NSRect(x: 0, y: padY, width: padImg.size.width, height: padImg.size.height))
            connImg.draw(in: NSRect(x: padImg.size.width + gap, y: connY, width: connImg.size.width, height: connImg.size.height))
            return true
        }
        combined.isTemplate = false
        return combined
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }

        guard let primary = monitor.primaryController else {
            let img = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: "Controller")
            img?.isTemplate = true
            button.image = img
            button.attributedTitle = NSAttributedString(string: "")
            return
        }

        button.image = makeStatusBarIcon(connection: primary.connectionType, color: primary.health.nsColor)

        let text: String
        if let avg = primary.averageMs, !primary.isIdle {
            text = String(format: " %.0f ms", avg)
        } else if primary.isLowBattery {
            text = " !"
        } else {
            text = " —"
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: primary.health.nsColor
        ]
        button.attributedTitle = NSAttributedString(string: text, attributes: attrs)
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

@main
struct PadPingApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
