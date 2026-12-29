import SwiftUI
import AppKit
import IOKit
import IOKit.hid
import IOBluetooth
import GameController
import ServiceManagement
import Combine

// MARK: - Models

enum ConnectionType: String {
    case bluetooth = "Bluetooth"
    case wirelessDongle = "Sem fio (adaptador)"
    case wired = "Via cabo"

    var icon: String {
        switch self {
        case .bluetooth: return "dot.radiowaves.left.and.right"
        case .wirelessDongle: return "wifi"
        case .wired: return "cable.connector"
        }
    }
}

enum SignalQuality: String {
    case excellent = "Excelente"
    case good = "Bom"
    case fair = "Regular"
    case weak = "Fraco"
    case unknown = "—"

    var color: Color {
        switch self {
        case .excellent: return .green
        case .good: return .green
        case .fair: return .yellow
        case .weak: return .red
        case .unknown: return .secondary
        }
    }

    static func from(rssi: Int) -> SignalQuality {
        if rssi == 127 || rssi == 0 { return .unknown }
        if rssi >= -55 { return .excellent }
        if rssi >= -68 { return .good }
        if rssi >= -78 { return .fair }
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
        case .good: return .systemGreen
        case .warning: return .systemYellow
        case .bad: return .systemRed
        case .idle: return .secondaryLabelColor
        }
    }

    var color: Color {
        switch self {
        case .good: return .green
        case .warning: return .yellow
        case .bad: return .red
        case .idle: return .secondary
        }
    }

    var label: String {
        switch self {
        case .good: return "Estável"
        case .warning: return "Oscilando"
        case .bad: return "Atraso alto"
        case .idle: return "Em espera"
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
    let onPacket: (String, TimeInterval) -> Void
    var buffer = [UInt8](repeating: 0, count: 256)

    init(id: String, onPacket: @escaping (String, TimeInterval) -> Void) {
        self.id = id
        self.onPacket = onPacket
    }
}

@MainActor
final class ControllerMonitor: ObservableObject {
    @Published var controllers: [ControllerMetrics] = []
    @Published var selectedControllerID: String?
    @Published var launchAtLogin: Bool = false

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
        GCController.shouldMonitorBackgroundEvents = true
        setupHIDManager()
        setupGameControllerObservers()
        startPollingTimer()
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
        if t.contains("usb") {
            return .wired
        }
        return .wired
    }

    private func handleGCControllerConnected(_ ctrl: GCController) {
        let name = (ctrl.vendorName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Controle"
        // If already tracked via HID with matching name, just refresh battery/status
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
        let name = (product?.isEmpty == false) ? product! : "Controle"
        let connType = detectConnectionType(transport: transport, product: name, manufacturer: manufacturer)
        let serial = (IOHIDDeviceGetProperty(device, kIOHIDSerialNumberKey as CFString) as? String) ?? ""
        let location = (IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int) ?? Int(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        let id = serial.isEmpty ? "\(name)-\(location)" : serial

        deviceIDs[device] = id

        let ctx = HIDReportContext(id: id) { [weak self] devID, now in
            Task { @MainActor in
                self?.recordPacket(for: devID, at: now)
            }
        }
        deviceContexts[device] = ctx

        let ctxPtr = Unmanaged.passUnretained(ctx).toOpaque()
        ctx.buffer.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            IOHIDDeviceRegisterInputReportCallback(
                device,
                base,
                buf.count,
                { context, _, _, _, _, _, _ in
                    guard let context else { return }
                    let reportCtx = Unmanaged<HIDReportContext>.fromOpaque(context).takeUnretainedValue()
                    let now = Date.timeIntervalSinceReferenceDate
                    reportCtx.onPacket(reportCtx.id, now)
                },
                ctxPtr
            )
        }

        if !controllers.contains(where: { $0.id == id }) {
            controllers.append(ControllerMetrics(id: id, name: name, connectionType: connType))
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

                // Keep only the latest slice so metrics react quickly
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
        let btDevices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [])
            .filter { $0.isConnected() }

        let gcControllers = GCController.controllers()

        for idx in controllers.indices {
            let name = controllers[idx].name.lowercased()

            // Bluetooth signal quality (only relevant for Bluetooth controllers)
            if controllers[idx].connectionType == .bluetooth {
                if let bt = btDevices.first(where: { dev in
                    let btName = (dev.name ?? "").lowercased()
                    return !btName.isEmpty && (btName.contains(name) || name.contains(btName))
                }) ?? btDevices.first(where: { dev in
                    let btName = (dev.name ?? "").lowercased()
                    return btName.contains("controller") || btName.contains("joy-con") || btName.contains("pro") || btName.contains("dualsense") || btName.contains("dualshock") || btName.contains("xbox")
                }) {
                    let rssi = Int(bt.rawRSSI())
                    controllers[idx].signalQuality = SignalQuality.from(rssi: rssi)
                } else {
                    controllers[idx].signalQuality = .unknown
                }
            } else {
                controllers[idx].signalQuality = .unknown
            }

            // Battery via GameController
            if let gc = gcControllers.first(where: { ctrl in
                let vendor = (ctrl.vendorName ?? "").lowercased()
                return !vendor.isEmpty && (vendor.contains(name) || name.contains(vendor))
            }) ?? (controllers.count == 1 ? gcControllers.first : nil) {
                if let battery = gc.battery {
                    let level = Int(round(battery.batteryLevel * 100))
                    if level >= 0 && level <= 100 {
                        controllers[idx].batteryPercent = level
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
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .controlBackgroundColor))

                Path { path in
                    for (i, val) in values.enumerated() {
                        let x = width * CGFloat(i) / CGFloat(count)
                        let normalized = min(max(val / maxVal, 0), 1)
                        let y = height - (height * 0.85 * CGFloat(normalized)) - 3
                        if i == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                Text("Últimos 30s")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .padding(4)
            }
        }
        .frame(height: 54)
    }
}

// MARK: - Popover View

struct PopoverView: View {
    @ObservedObject var monitor: ControllerMonitor
    let onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "gamecontroller.fill")
                    .foregroundStyle(monitor.primaryController?.health.color ?? .secondary)
                Text("PadPing")
                    .font(.headline)
                Spacer()
                if let primary = monitor.primaryController {
                    Text(primary.health.label)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(primary.health.color.opacity(0.18))
                        .foregroundStyle(primary.health.color)
                        .clipShape(Capsule())
                }
            }

            Divider()

            if monitor.controllers.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "antenna.radiowaves.left.and.right.slash")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Nenhum controle conectado")
                        .font(.subheadline.weight(.medium))
                    Text("Conecte seu controle por Bluetooth, adaptador sem fio ou cabo para acompanhar a resposta em tempo real.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                if let primary = monitor.primaryController {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            if let avg = primary.averageMs, !primary.isIdle {
                                Text(String(format: "%.0f ms", avg))
                                    .font(.system(size: 28, weight: .bold, design: .rounded))
                                    .foregroundStyle(primary.health.color)
                                if let hz = primary.packetsPerSecond {
                                    Text("\(hz) leituras/s")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Text("Em espera")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }

                        if primary.isIdle {
                            Text("Mova um analógico ou aperte um botão para medir.")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }

                        StabilityGraphView(values: primary.history, tint: primary.health.color)

                        HStack(spacing: 14) {
                            if primary.connectionType == .bluetooth {
                                Label(
                                    "Sinal: \(primary.signalQuality.rawValue)",
                                    systemImage: primary.connectionType.icon
                                )
                                .font(.caption)
                                .foregroundStyle(primary.signalQuality.color)
                            } else {
                                Label(
                                    primary.connectionType.rawValue,
                                    systemImage: primary.connectionType.icon
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if let bat = primary.batteryPercent {
                                Label(
                                    primary.isCharging ? "\(bat)% (carregando)" : "\(bat)%",
                                    systemImage: batteryIcon(for: bat, charging: primary.isCharging)
                                )
                                .font(.caption)
                                .foregroundStyle(primary.isLowBattery ? .red : .secondary)
                            }
                        }

                        if primary.isLowBattery {
                            HStack(spacing: 6) {
                                Image(systemName: "battery.25percent")
                                    .foregroundStyle(.red)
                                Text("Bateria fraca no controle — conecte o carregador.")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }

                if monitor.controllers.count > 1 {
                    Divider()
                    Text("Controles conectados")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(monitor.controllers) { ctrl in
                        Button {
                            monitor.selectedControllerID = ctrl.id
                        } label: {
                            HStack {
                                Circle()
                                    .fill(ctrl.health.color)
                                    .frame(width: 8, height: 8)
                                Text(ctrl.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                Image(systemName: ctrl.connectionType.icon)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                Spacer()
                                if let ms = ctrl.averageMs, !ctrl.isIdle {
                                    Text(String(format: "%.0f ms", ms))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("—")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                if ctrl.id == monitor.primaryController?.id {
                                    Image(systemName: "checkmark")
                                        .font(.caption2)
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()

            HStack {
                Toggle("Iniciar com o Mac", isOn: Binding(
                    get: { monitor.launchAtLogin },
                    set: { monitor.toggleLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)

                Spacer()

                Button("Sair") {
                    onQuit()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 280)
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
                self?.updateStatusButton()
            }
        }
        updateStatusButton()
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }

        guard let primary = monitor.primaryController else {
            let img = NSImage(systemSymbolName: "gamecontroller", accessibilityDescription: "Controle")
            img?.isTemplate = true
            button.image = img
            button.attributedTitle = NSAttributedString(string: "")
            return
        }

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(.init(paletteColors: [primary.health.nsColor]))
        let img = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "Controle")?
            .withSymbolConfiguration(symbolConfig)
        img?.isTemplate = false
        button.image = img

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
