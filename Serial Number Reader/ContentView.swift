import JTKit
import SwiftUI

struct ContentView: View {
    let monitor: USBDeviceMonitor
    let jamf: JamfStore
    let appleBusiness: AppleBusinessStore
    let actions: DeviceActionController
    let restore: RestoreController

    @Environment(UpdateChecker.self) private var updates
    /// Edit › Undo puts removed rows back.
    @Environment(\.undoManager) private var undoManager
    @State private var selectedDeviceID: USBDevice.ID?
    /// The detail column's height and the bars' own height: the bars above
    /// the details take at most 40% of it and scroll beyond that.
    @State private var detailHeight: CGFloat = 0
    @State private var barsHeight: CGFloat = 0

    private var selectedDevice: USBDevice? {
        monitor.devices.first { $0.id == selectedDeviceID }
    }

    /// The selected device's Jamf lookup, for its announcement.
    private struct SelectedLookup: Equatable {
        let deviceID: USBDevice.ID
        let state: JamfLookupState
    }

    private var selectedLookup: SelectedLookup? {
        selectedDevice.map { SelectedLookup(deviceID: $0.id, state: jamf.state(for: $0)) }
    }

    var body: some View {
        NavigationSplitView {
            Group {
                if monitor.devices.isEmpty {
                    ContentUnavailableView {
                        Label("Connect an iPhone, iPad or Mac over USB", systemImage: "cable.connector")
                    } description: {
                        Text("Devices in Normal, Recovery and DFU mode are detected automatically — including devices that won’t boot.")
                    } actions: {
                        if let demo = monitor.demo?.mode, !demo.isOn {
                            Button("Try \(DemoMode.title)") { demo.isOn = true }
                                .help("Show a pretend iPhone with sample Jamf data. Nothing is sent to a device or a tenant.")
                        }
                    }
                } else {
                    List(monitor.devices, selection: $selectedDeviceID) { device in
                        DeviceRow(device: device, jamfState: jamf.state(for: device),
                                  partOfJob: restore.jobKind(involving: device))
                            .contextMenu {
                                Button("Remove from List", role: .destructive) {
                                    monitor.removeFromList(device.id, undoManager: undoManager)
                                }
                                .disabled(device.isConnected)
                            }
                    }
                    // The Delete key (and Edit › Delete) removes a disconnected device.
                    .onDeleteCommand {
                        if let device = selectedDevice, !device.isConnected {
                            monitor.removeFromList(device.id, undoManager: undoManager)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 300, ideal: 340)
            // At the top, where it can't be pushed off screen with the
            // window's bottom edge (decided by Jordy on 2026-12-14).
            .safeAreaInset(edge: .top, spacing: 0) {
                if monitor.demo?.isOn == true {
                    DemoModeSidebarNote()
                }
            }
            .toolbar {
                Button {
                    monitor.clearDisconnected(undoManager: undoManager)
                } label: {
                    Label("Clear Disconnected", systemImage: "rectangle.stack.badge.minus")
                }
                .help("Remove all disconnected devices from the list")
                .disabled(!monitor.hasDisconnectedDevices)
            }
        } detail: {
            Group {
                if let device = selectedDevice {
                    DeviceDetailView(
                        device: device,
                        jamf: jamf,
                        appleBusiness: appleBusiness,
                        actions: actions,
                        restore: restore,
                        monitor: monitor
                    )
                    .id(device.id) // reset per-device view state on selection change
                } else {
                    ContentUnavailableView(
                        "No Device Selected",
                        systemImage: "sidebar.left",
                        description: Text(monitor.devices.isEmpty
                            ? "Connect an iPhone, iPad or Mac over USB."
                            : "Select a device from the list.")
                    )
                }
            }
            // In the detail column only, so it never covers the device list.
            // At most 40% of the column; beyond that the bars scroll, so the
            // device details always keep room (decided by Jordy on 2026-12-14).
            .safeAreaInset(edge: .top, spacing: 0) {
                ScrollView {
                    VStack(spacing: 0) {
                        RestoreBanner(restore: restore)
                        DeviceReturnBanner(actions: actions)
                        RetryWaitBar(waits: jamf.waits)
                        RetryWaitBar(waits: appleBusiness.waits)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barsHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                // Capped: the scroll bar stays visible, so it's clear more is below.
                .scrollIndicators(TopBars.isCapped(content: barsHeight, column: detailHeight) ? .visible : .automatic)
                .frame(height: TopBars.height(content: barsHeight, column: detailHeight))
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailHeight = $0 }
        }
        // A short title until a device is selected; then the device's
        // model and serial number (DeviceDetailView).
        .navigationTitle("Devices")
        .sheet(isPresented: Bindable(updates).isPresented) {
            UpdateView()
        }
        .task {
            monitor.start()
        }
        .onChange(of: monitor.devices, initial: true) {
            for device in monitor.devices {
                jamf.lookupIfNeeded(for: device)
            }
        }
        .onChange(of: monitor.devices.map(\.id), initial: true) { old, new in
            selectedDeviceID = DeviceSelection.next(selected: selectedDeviceID, old: old, new: new,
                                                    replacements: monitor.replacements)
        }
        // VoiceOver hears a device arrive or leave: the list changes without focus moving.
        .onChange(of: monitor.devices) { old, new in
            for device in new where device.isConnected && !old.contains(where: { $0.id == device.id }) {
                VoiceOver.announce("\(device.modelDisplayName) connected, \(device.mode.rawValue) mode")
            }
            for device in new where !device.isConnected
                && old.first(where: { $0.id == device.id })?.isConnected == true {
                VoiceOver.announce("\(device.modelDisplayName) disconnected")
            }
        }
        // And when the selected device's lookup has its answer (a booted
        // device's serial number comes from it).
        .onChange(of: selectedLookup) { old, new in
            guard let old, let new, old.deviceID == new.deviceID, old.state == .loading,
                  let device = selectedDevice else { return }
            switch new.state {
            case .found(let record):
                VoiceOver.announce(device.serialNumber == nil && record.serialNumber != nil
                                   ? "Serial number found in \(jamf.productName)"
                                   : "Found in \(jamf.productName)")
            case .noMatch:
                VoiceOver.announce("No matching device in \(jamf.productName).")
            case .multipleMatches(let count):
                VoiceOver.announce("\(count) devices match in \(jamf.productName) — the record is ambiguous.")
            case .failed(let message):
                VoiceOver.announce(message, important: true)
            case .notConfigured, .unavailable, .loading:
                break
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                @Bindable var connections = jamf.connections
                ConnectionPicker(store: connections.connections,
                                 role: jamf.connectionRole(selection: $connections.activeID),
                                 help: "The Jamf connection in use") {
                    DemoModeSwitch(actions: actions, restore: restore)
                }
            }
            // Hidden until an Apple account is saved (or in demo mode): the
            // lookup is optional, and an empty picker is unexplained chrome.
            if !jamf.connections.appleConnections.isEmpty || appleBusiness.isDemo {
                ToolbarItem(placement: .navigation) {
                    @Bindable var connections = jamf.connections
                    ConnectionPicker(store: connections.connections,
                                     role: appleBusiness.connectionRole(selection: $connections.activeAppleID),
                                     help: "The Apple Business or Apple School Manager account in use") {
                        DemoModeSwitch(actions: actions, restore: restore)
                    }
                }
            }
        }
        .onChange(of: jamf.configurationGeneration) {
            // The connection changed: cached results were dropped — look up again.
            for device in monitor.devices {
                jamf.lookupIfNeeded(for: device)
            }
        }
    }
}

// MARK: - Selection

/// Which row is selected after the device list changed.
nonisolated enum DeviceSelection {
    /// - A selected row that is still listed stays selected.
    /// - A selected row that was removed (Delete, Remove from List, Clear
    ///   Disconnected) gives way to its neighbor: the next older row, else
    ///   the one above, else nothing. Never the newest device, which may be
    ///   another one entirely. When the device itself came back as a new row
    ///   at the same time (a reboot replaces its own old row), that row.
    /// - With nothing selected, a device that just connected is selected;
    ///   at launch, the newest one.
    /// - A selected row merged into the same device's row in another mode
    ///   (`USBDeviceMonitor.mergeModeChange`): that row.
    static func next(selected: USBDevice.ID?, old: [USBDevice.ID], new: [USBDevice.ID],
                     replacements: [USBDevice.ID: USBDevice.ID] = [:]) -> USBDevice.ID? {
        let added = new.filter { !old.contains($0) }
        guard let selected else {
            return old == new ? new.first : added.first
        }
        if new.contains(selected) { return selected }
        if let merged = replacements[selected], new.contains(merged) { return merged }
        guard let index = old.firstIndex(of: selected) else { return added.first }
        if let replacement = added.first { return replacement }
        if let older = old[(index + 1)...].first(where: new.contains) { return older }
        return old[..<index].last(where: new.contains)
    }
}

// MARK: - Bars above the details

nonisolated enum TopBars {
    /// The share of the detail column the bars may take before they scroll.
    static let maximumShare: CGFloat = 0.4

    /// The bars' height: all of them while they fit in 40% of the column,
    /// else 40% of it, and they scroll.
    static func height(content: CGFloat, column: CGFloat) -> CGFloat {
        guard column > 0 else { return content }
        return min(content, (column * maximumShare).rounded(.down))
    }

    /// Whether the bars are taller than their share, and scroll.
    static func isCapped(content: CGFloat, column: CGFloat) -> Bool {
        height(content: content, column: column) < content
    }
}

// MARK: - Retry waits

/// While Jamf asked to wait before a request is tried again ("Jamf asked to
/// wait 40 s"): what is going on, and Stop, which ends the wait at once.
struct RetryWaitBar: View {
    let waits: RequestWaits

    var body: some View {
        if let text = waits.statusText {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(text)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Stop") { waits.cancelAll() }
                        .help("Stop waiting: the request isn’t sent again")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
            }
            .background(.bar)
            .accessibilityElement(children: .contain)
        }
    }
}

// MARK: - Demo Mode

/// JTKit's "Demo Mode" switch, for the picker and the Connection menu. Dimmed
/// while a USB action or a restore runs, so demo mode can't cut into it.
struct DemoModeSwitch: View {
    let actions: DeviceActionController
    let restore: RestoreController

    var body: some View {
        DemoModeToggle(demo: AppDemo.mode)
            .disabled(actions.runningAction != nil || restore.isRunning)
    }
}

/// Above the device list in demo mode: real devices are hidden.
struct DemoModeSidebarNote: View {
    var body: some View {
        VStack(spacing: 0) {
            Label("Real devices aren’t shown in Demo Mode.", systemImage: "testtube.2")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            Divider()
        }
        .background(.bar)
    }
}

// MARK: - List row

struct DeviceRow: View {
    let device: USBDevice
    let jamfState: JamfLookupState
    /// Set when the device is passing through this mode as part of a Restore
    /// or Revive, so missing identifiers are expected rather than a problem.
    var partOfJob: RestoreController.Job.Kind? = nil

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.title2)
                .accessibilityHidden(true)
                .foregroundStyle(device.isConnected ? AnyShapeStyle(modeColor) : AnyShapeStyle(.secondary))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    // The model name wins space over the OS version; badges
                    // never truncate.
                    Text(device.modelDisplayName)
                        .font(.headline)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if let os = device.lockdownInfo?.productVersion {
                        Text(osShortName + " " + os)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    ModeBadge(mode: device.mode)
                        .fixedSize()
                    if !device.isConnected {
                        StatusBadge("Disconnected", style: .neutral)
                            .fixedSize()
                    }
                }
                Text(serialLine)
                    .font(.callout)
                    .monospaced()
                    .foregroundStyle(device.serialNumber == nil && jamfSerial == nil ? .secondary : .primary)
                    .lineLimit(1)
                Text(jamfStatusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .help(connectionTooltip)
        // One VoiceOver element per row: model, OS, mode, serial, Jamf status.
        .accessibilityElement(children: .combine)
    }

    private var jamfSerial: String? {
        if case .found(let record) = jamfState { return record.serialNumber }
        return nil
    }

    private var serialLine: String {
        if let serial = device.serialNumber ?? jamfSerial { return serial }
        if let partOfJob { return "Part of the \(partOfJob == .restore ? "restore" : "revive") — no serial in this stage" }
        // Booted devices, and DFU devices identified through Configurator,
        // can only get their serial from Jamf.
        let serialComesFromJamf = device.mode == .normal || (device.mode == .dfu && device.jamfQuery != nil)
        guard serialComesFromJamf else { return device.serialStatusText }
        // A booted device's serial can only come from Jamf — be precise
        // about why it isn't available, in the detail view's words.
        return jamfState.serialUnavailableText
    }

    private var connectionTooltip: String {
        let connected = "Connected \(device.connectedAt.formatted(date: .omitted, time: .standard))"
        guard let disconnectedAt = device.disconnectedAt else { return connected }
        return "\(connected) · Disconnected \(disconnectedAt.formatted(date: .omitted, time: .standard))"
    }

    private var jamfStatusLine: String {
        switch jamfState {
        case .notConfigured: "Jamf: no connection"
        case .unavailable(let reason): "Jamf: \(reason)"
        case .loading: "Jamf: looking up…"
        case .found(let record): "Jamf: \(record.name ?? "matched") · \(record.managed == true ? "Managed" : "Unmanaged")"
        case .noMatch: "Jamf: no match"
        case .multipleMatches(let count): "Jamf: \(count) matches"
        case .failed: "Jamf: lookup failed"
        }
    }

    private var osShortName: String {
        device.lockdownInfo?.deviceClass == "iPad" ? "iPadOS" : "iOS"
    }

    private var iconName: String {
        // A booted device reports its class; trust that over name heuristics.
        switch device.lockdownInfo?.deviceClass {
        case "iPad": return "ipad"
        case "iPhone", "iPod": return "iphone"
        default: break
        }
        // A running or restoring Mac named itself "Mac" on USB.
        if device.modelInfo?.isMac == true || device.mode == .running || device.isMacByUSBName {
            return "laptopcomputer"
        }
        if device.modelDisplayName.localizedCaseInsensitiveContains("ipad") { return "ipad" }
        // Opaque DFU devices expose no identifiers — don't imply a device type.
        if device.isOpaqueDFU { return "apple.logo" }
        return "iphone"
    }

    private var modeColor: Color { device.mode.color }
}

extension DeviceMode {
    /// The sidebar icon's and the badge's color. Running has Normal's green
    /// (started up); Restoring is blue (work in progress, not a problem).
    var color: Color {
        switch self {
        case .normal, .running: .green
        case .recovery: .orange
        case .dfu: .red
        case .restoring: .blue
        }
    }
}

struct ModeBadge: View {
    let mode: DeviceMode

    var body: some View {
        // JTKit's badge: primary text on a wash of the mode's color, readable
        // at caption size in light and dark, stronger with Increase Contrast.
        StatusBadge(mode.rawValue, style: .colored(mode.color))
    }
}

#Preview {
    // Never the real devices or the saved connections: the preview shows demo mode.
    ContentView(monitor: .preview, jamf: .preview, appleBusiness: .preview, actions: .preview, restore: .preview)
        .environment(UpdateChecker(configuration: UpdateConfiguration(owner: "JordyThery", repository: "Serial-Number-Reader", appName: "Serial Number Reader")))
}
