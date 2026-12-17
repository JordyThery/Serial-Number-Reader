import AppKit
import CoreImage.CIFilterBuiltins
import JTKit
import SwiftUI

/// Runs the Apple Business lookup again when the serial number becomes known
/// or the account changes.
private struct AppleBusinessLookupKey: Hashable {
    let serial: String?
    let generation: Int
}

/// Restarts the port check when the row is selected or marked disconnected.
private struct PortCheckKey: Hashable {
    let deviceID: UInt64
    let isConnected: Bool
}

struct DeviceDetailView: View {
    let device: USBDevice
    let jamf: JamfStore
    let appleBusiness: AppleBusinessStore
    /// Shared app-wide so only one action runs at a time and errors survive
    /// selection changes.
    let actions: DeviceActionController
    /// Shared app-wide: one Restore or Revive at a time.
    let restore: RestoreController
    let monitor: USBDeviceMonitor

    /// Raw descriptor fields are collapsed by default — they're diagnostic
    /// detail and take a lot of vertical space.
    @State private var descriptorFieldsExpanded = false
    @State private var showingRestore = false
    @State private var showingRevive = false
    /// The asset tag editor is open: Remove from List waits (⌘⌫ also deletes text).
    @State private var editingAssetTag = false
    /// Why Restart and Enter DFU can't reach this device: its own USB-C port
    /// can't be found (a hub, a dock, an Intel Mac); nil when they can.
    /// Read by the timer in `body`, never while drawing; refused until read.
    @State private var portRefusal: USBCPort.Refusal? = .portUnknown
    /// Restart or Enter DFU asked for a running Mac, waiting for the
    /// confirmation (from the buttons and the Device menu alike).
    @State private var pendingMacPowerAction: RunningMacPowerAction?
    /// Remove Trust asked for, waiting for the confirmation: it can't be
    /// undone from here (from the button and the Device menu alike).
    @State private var confirmingRemoveTrust = false
    /// Edit › Undo puts a removed row back.
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Form {
            deviceSection

            // The serial number is what people come for: right under the
            // device, above the actions (decided by Jordy on 2026-12-14).
            identifierSection

            if device.isConnected {
                if device.mode.offersPowerActions {
                    actionsSection
                } else {
                    noActionsSection
                }
            }

            if showsDFUSection {
                dfuSection
            }

            if let descriptor = device.descriptor, !descriptor.fields.isEmpty {
                descriptorSection(descriptor)
            }

            jamfSection

            if appleBusiness.isConfigured {
                appleBusinessSection
            }
        }
        .formStyle(.grouped)
        // The window says which device: its model, and its serial number
        // when known, else its mode.
        .navigationTitle(device.modelDisplayName)
        .navigationSubtitle(knownSerial ?? "\(device.mode.rawValue) mode")
        .task { monitor.refreshTrust(deviceID: device.id) }
        // The serial number is known from the device (Recovery) or, in Normal
        // mode, once Jamf has answered; an account change looks up again.
        .task(id: AppleBusinessLookupKey(serial: knownSerial, generation: appleBusiness.configurationGeneration)) {
            appleBusiness.lookupIfNeeded(serial: knownSerial)
        }
        .sheet(isPresented: $showingRestore) {
            RestoreSheet(device: device, serialNumber: knownSerial, jamfName: jamfRecord?.name, restore: restore)
        }
        .sheet(isPresented: $showingRevive) {
            ReviveSheet(device: device, serialNumber: knownSerial, jamfName: jamfRecord?.name, restore: restore)
        }
        // The editor closes when the Jamf record goes away (another
        // connection, no match, a failed lookup), so Retry Lookup and Remove
        // from List aren't left dimmed without a visible reason.
        .onChange(of: jamfRecord == nil) { _, recordGone in
            if recordGone { editingAssetTag = false }
        }
        // The Device menu: the same actions, on the same conditions.
        .focusedSceneValue(\.deviceActions, menuActions)
        .alert("Remove Trust for \(device.modelDisplayName)?", isPresented: $confirmingRemoveTrust) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Trust", role: .destructive) { removeTrust() }
        } message: {
            Text("The pairing is removed on this Mac and on the device. To use Enter Recovery again on iOS 27 and later, unlock the device, tap Trust and enter its passcode.")
        }
        // Which USB-C port the device is on, read again every few seconds:
        // a port that reported no connection a moment ago may now (the
        // check runs again before the password, and again as root).
        // Restarted when the row is marked disconnected, so a gone device isn't asked.
        .task(id: PortCheckKey(deviceID: device.id, isConnected: device.isConnected)) {
            while !Task.isCancelled {
                // A restoring device gets no actions, so its port isn't read.
                let checks = device.isConnected && device.mode.offersPowerActions
                portRefusal = checks ? actions.portRefusal(for: device) : nil
                guard checks else { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// What the Device menu offers for this device; nil where the button
    /// isn't shown or is dimmed, and for every device action while the
    /// Restore or Revive sheet is open.
    private var menuActions: DeviceMenuActions {
        let can = availability(sheetOpen: showingRestore || showingRevive || pendingMacPowerAction != nil
                               || confirmingRemoveTrust)
        let deviceID = device.id
        return DeviceMenuActions(
            enterRecovery: can.enterRecovery ? { actions.enterRecovery(device: device) } : nil,
            bootToNormal: can.bootToNormal ? { actions.bootToNormal(device: device) } : nil,
            restart: can.restart ? { request(.restart) } : nil,
            enterDFU: can.enterDFU ? { request(.enterDFU) } : nil,
            restore: can.restore ? { showingRestore = true } : nil,
            revive: can.restore ? { showingRevive = true } : nil,
            removeTrust: can.removeTrust ? { confirmingRemoveTrust = true } : nil,
            retryLookup: can.retryLookup ? { retryLookups() } : nil,
            removeFromList: can.removeFromList ? { monitor.removeFromList(deviceID, undoManager: undoManager) } : nil
        )
    }

    /// Remove Trust, once confirmed.
    private func removeTrust() {
        let deviceID = device.id
        actions.removeTrust(device: device) { monitor.markUntrusted(deviceID: deviceID) }
    }

    /// Restart or Enter DFU from a button or the Device menu: a running Mac
    /// asks for a confirmation first, other devices go straight on (to the
    /// administrator password). A running Mac restarts at once, so its
    /// confirmation has no default button: Return does nothing, Esc cancels
    /// (decided by Jordy on 2026-12-14).
    private func request(_ action: RunningMacPowerAction) {
        guard device.mode == .running else { return perform(action) }
        pendingMacPowerAction = action
        NoDefaultConfirmation.present(title: action.title(for: device), message: action.message(for: device),
                                      confirmTitle: action.buttonTitle) { confirmed in
            pendingMacPowerAction = nil
            if confirmed { perform(action) }
        }
    }

    private func perform(_ action: RunningMacPowerAction) {
        switch action {
        case .restart: actions.restart(device: device)
        case .enterDFU: actions.enterDFU(device: device)
        }
    }

    /// Which actions are possible now, for the buttons and the Device menu.
    private func availability(sheetOpen: Bool = false) -> DeviceActionAvailability {
        DeviceActionAvailability(device: device, busy: isBusy || sheetOpen, editingAssetTag: editingAssetTag,
                                 portRefusal: portRefusal,
                                 configuratorAvailable: actions.isConfiguratorAvailable,
                                 jamfState: jamf.state(for: device),
                                 appleState: appleBusiness.isConfigured ? appleBusiness.state(forSerial: knownSerial) : nil)
    }

    /// Retry Lookup (the button and Device › Retry Lookup, ⌘R): the Jamf
    /// lookup and the Apple one, both again.
    private func retryLookups() {
        jamf.refresh(for: device)
        appleBusiness.refresh(serial: knownSerial)
    }

    /// Whether the Jamf section shows Retry Lookup; else the Apple section
    /// does, so there is one button in the view.
    private var jamfSectionShowsRetry: Bool {
        switch jamf.state(for: device) {
        case .found, .noMatch, .multipleMatches, .failed: true
        case .notConfigured, .unavailable, .loading: false
        }
    }

    private var jamfRecord: JamfDeviceRecord? {
        if case .found(let record) = jamf.state(for: device) { return record }
        return nil
    }

    private var knownSerial: String? { device.serialNumber ?? jamfRecord?.serialNumber }

    // MARK: Device

    private var deviceSection: some View {
        Section("Device") {
            LabeledContent("Mode") {
                ModeBadge(mode: device.mode)
            }
            LabeledContent("Model", value: device.modelDisplayName)
            if let identifier = device.modelInfo?.identifier {
                LabeledContent("Model Identifier", value: identifier)
            }
            if let os = device.lockdownInfo?.osDisplayName {
                LabeledContent("OS Version", value: os)
            }
            if let name = device.lockdownInfo?.deviceName {
                LabeledContent("Device Name", value: name)
            }
            if let name = device.usbProductName {
                LabeledContent("USB Product Name", value: name)
            }
            LabeledContent("USB Product ID", value: String(format: "0x%04X", device.productID))
        }
    }

    // MARK: Actions (power, mode, restore, trust)

    /// Any action — or a Restore/Revive — in progress blocks the others: they
    /// would interrupt each other.
    private var isBusy: Bool { actions.runningAction != nil || restore.isRunning }

    private var actionsSection: some View {
        let can = availability()
        let offers = DeviceActionAvailability.Offers(device: device)
        return Section {
            // Wraps onto a second line in a narrow window instead of cutting labels off.
            WrappingHStack(spacing: 10, lineSpacing: 8) {
                if offers.enterRecovery {
                    Button {
                        actions.enterRecovery(device: device)
                    } label: {
                        Label("Enter Recovery", systemImage: "arrow.counterclockwise")
                    }
                    .disabled(!can.enterRecovery)
                    .help("Reboot this device into Recovery mode, where its serial number is readable — no button presses or password needed")
                }

                if offers.bootToNormal {
                    Button {
                        actions.bootToNormal(device: device)
                    } label: {
                        Label("Boot to Normal", systemImage: "power")
                    }
                    .disabled(!can.bootToNormal)
                    .help("Reboot this device out of Recovery into normal operation")
                }

                if offers.restart {
                    Button {
                        request(.restart)
                    } label: {
                        Label("Restart", systemImage: "restart")
                    }
                    .disabled(!can.restart)
                    .help(portRefusal?.shortReason
                          ?? "Force-restart over this device’s USB-C port — requires an administrator password")
                }

                if offers.enterDFU {
                    Button {
                        request(.enterDFU)
                    } label: {
                        Label("Enter DFU", systemImage: "bolt.horizontal")
                    }
                    .disabled(!can.enterDFU)
                    .help(portRefusal?.shortReason
                          ?? "Reboot into DFU mode over this device’s USB-C port — requires an administrator password")
                }

                if offers.restore {
                    Button {
                        showingRestore = true
                    } label: {
                        Label("Restore…", systemImage: "arrow.down.circle")
                    }
                    .disabled(!can.restore)
                    .help(restoreUnavailableReason ?? "Erase the device and install the latest or a specific version of its operating system")

                    Button {
                        showingRevive = true
                    } label: {
                        Label("Revive…", systemImage: "cross.case")
                    }
                    .disabled(!can.restore)
                    .help(restoreUnavailableReason ?? "Reinstall the operating system and keep the device’s content")
                }

                if offers.removeTrust {
                    Button {
                        confirmingRemoveTrust = true
                    } label: {
                        Label("Remove Trust", systemImage: "lock.open.trianglebadge.exclamationmark")
                    }
                    .disabled(!can.removeTrust)
                    .help(actions.isConfiguratorAvailable
                          ? "Remove the pairing between this Mac and the device, on both sides"
                          : Configurator.notInstalledHelp)
                }

                if let running = actions.runningAction {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("\(running.title) in progress")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if actions.trustRequiredDeviceID == device.id {
                trustGuidance
            }

            // Where DFU mode is reached from (in DFU already, it's done).
            if device.modelInfo?.isMac == true, device.mode == .recovery {
                macDFUTips
            }

            // Only on the device it is about, not on whichever one is selected.
            if let error = actions.lastError, actions.lastErrorTarget?.isSameDevice(as: .init(device)) == true {
                TintedLabel(error, systemImage: "xmark.octagon.fill", tint: .red)
                    .font(.caption)
            }
        } header: {
            Text("Actions")
        } footer: {
            Text(actionsFooterText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// A restoring device: no buttons, and why.
    private var noActionsSection: some View {
        Section("Actions") {
            Label(Self.noActionsText(for: device), systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// The footer of a running Mac's actions (Restart and Enter DFU), and why
    /// a restoring device has none (named as what it is). The other modes
    /// have their own footer (`actionsFooterText`), so they get "".
    nonisolated static func noActionsText(for device: USBDevice) -> String {
        switch device.mode {
        case .running:
            "Restart and Enter DFU need the Mac’s own USB-C port, connected directly to this Mac, and an administrator password. The Mac restarts at once, without shutting down."
        case .restoring:
            "This \(device.kindName) is being restored. Serial Number Reader sends it nothing over USB, whichever app runs the restore."
        case .normal, .recovery, .dfu:
            ""
        }
    }

    /// Shown when the device refused Enter Recovery because it doesn't trust
    /// this Mac (iOS 27 and later).
    private var trustGuidance: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(DeviceActionController.trustRequiredText, systemImage: "lock.shield")
                .font(.callout.weight(.semibold))
            Text("Unlock the device, tap Trust and enter its passcode, then click Enter Recovery again. Or enter Recovery mode with the buttons:")
                .font(.callout)
                .foregroundStyle(.secondary)
            recoverySteps
        }
        .padding(.vertical, 4)
    }

    /// The button steps for this model, each with the Apple page it follows.
    private var recoverySteps: some View {
        ForEach(recoveryModeSteps, id: \.text) { steps in
            VStack(alignment: .leading, spacing: 4) {
                Text(steps.text)
                    .font(.callout)
                    .textSelection(.enabled)
                Link(steps.pageTitle, destination: steps.page)
                    .font(.callout)
            }
        }
    }

    /// Empty for a Mac: only the Mac DFU tips apply to it.
    private var recoveryModeSteps: [RecoveryModeInstructions.Steps] {
        RecoveryModeInstructions.steps(forModelIdentifier: device.modelInfo?.identifier)
    }

    /// For a Mac: from Apple's "How to revive or restore Mac firmware"
    /// (support.apple.com/108900) and "How to identify the DFU port on Mac"
    /// (support.apple.com/120694).
    private var macDFUTips: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("For DFU mode, connect the cable to this device’s DFU port (which port depends on the model) and leave its other USB ports empty except for power. If the Mac running Serial Number Reader asks to allow the accessory to connect, click Allow.",
                  systemImage: "lightbulb")
                .font(.callout)
                .foregroundStyle(.secondary)
            Link("How to identify the DFU port on Mac", destination: Self.macDFUPortPage)
                .font(.callout)
        }
    }

    static let macDFUPortPage = URL(string: "https://support.apple.com/120694")!

    /// Why Restore and Revive can't run for this device, or nil when they can.
    private var restoreUnavailableReason: String? {
        DeviceActionAvailability.restoreUnavailableReason(device: device, configuratorAvailable: actions.isConfiguratorAvailable)
    }


    /// Short: each button's help says the rest.
    private var actionsFooterText: String {
        var text = switch device.mode {
        case .normal:
            "Enter Recovery makes the serial number readable; on iOS 27 and later the device must trust this Mac. Restart and Enter DFU need a USB-C device and an administrator password."
        case .recovery:
            "Restore erases the device; Revive keeps its content. Both use Apple Configurator. Restart and Enter DFU need a USB-C device and an administrator password."
        case .dfu:
            "Restore erases the device; Revive keeps its content. Both use Apple Configurator. Restart needs a USB-C device and an administrator password."
        case .running, .restoring:
            Self.noActionsText(for: device)
        }
        if let portRefusal {
            text += " Restart and Enter DFU are off: " + portRefusal.message
        }
        if PretendIPhone.isPretend(device) {
            text += " Demo Mode: every action is simulated."
        }
        return text
    }

    // MARK: Identifiers

    private var identifierSection: some View {
        Section("Identifiers") {
            if let serial = device.serialNumber {
                CopyableRow(label: "Serial Number", value: serial, showsQR: true)
            } else if device.mode == .recovery {
                LabeledContent("Serial Number") {
                    Text(USBDevice.noSRNM)
                        .foregroundStyle(.secondary)
                }
            } else if device.mode == .restoring {
                LabeledContent("Serial Number") {
                    Text(USBDevice.notReadableWhileRestoring)
                        .foregroundStyle(.secondary)
                }
            } else if device.mode == .dfu, device.jamfQuery == nil {
                LabeledContent("Serial Number") {
                    Text("Not readable in DFU mode")
                        .foregroundStyle(.secondary)
                }
            } else {
                jamfSerialRow
            }

            if let udid = device.displayUDID {
                CopyableRow(label: "UDID", value: udid)
            }
            if let ecid = device.ecid {
                CopyableRow(label: "ECID", value: ecid)
            }
        }
    }

    /// Serial row when the serial can only come from Jamf (booted devices, and
    /// DFU devices identified through Configurator), stating exactly why it
    /// is or isn't available.
    @ViewBuilder
    private var jamfSerialRow: some View {
        switch jamf.state(for: device) {
        case .found(let record):
            if let serial = record.serialNumber {
                CopyableRow(label: "Serial Number (from Jamf)", value: serial, showsQR: true)
            } else {
                unavailableSerialRow(JamfLookupState.found(record).serialUnavailableText)
            }
        case let state:
            // The sidebar's words for the same state.
            unavailableSerialRow(state.serialUnavailableText)
        }
    }

    private func unavailableSerialRow(_ text: String) -> some View {
        LabeledContent("Serial Number") {
            Text(text).foregroundStyle(.secondary)
        }
    }

    // MARK: DFU help

    private var dfuSection: some View {
        Section(recoveryModeSteps.isEmpty ? "DFU Mode" : "Exit DFU → Enter Recovery Mode") {
            if device.serialFromEarlierMode != nil {
                Text(Self.carriedSerialNote(for: device))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if device.isOpaqueDFU {
                if device.configurator != nil {
                    Text("Identified through Apple Configurator. Its serial number isn’t available over USB in DFU mode — it comes from Jamf when the device is enrolled, or appears in Recovery mode.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    WarningLabel("This device generation exposes no model, ECID or serial over USB in DFU mode (it enumerates as a locked-down “Debug USB” function). "
                         + (actions.isConfiguratorAvailable
                            ? "Apple Configurator hasn’t identified it yet."
                            : "With Apple Configurator installed, Serial Number Reader identifies it automatically."))
                        .font(.callout)
                }
            }
            if !recoveryModeSteps.isEmpty {
                Text("The serial number is readable in Recovery mode. Follow these steps; the device will reappear here automatically.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                recoverySteps
            }
        }
    }

    /// A Mac in DFU gets no button steps, so its section only has the
    /// Configurator note, or where its serial number came from.
    private var showsDFUSection: Bool {
        device.mode == .dfu
            && (!recoveryModeSteps.isEmpty || device.isOpaqueDFU || device.serialFromEarlierMode != nil)
    }

    /// The DFU Mode note of a Mac whose serial number came from its running
    /// row (the same ECID).
    nonisolated static func carriedSerialNote(for device: USBDevice) -> String {
        (device.configurator != nil ? "Identified through Apple Configurator. " : "")
            + "The serial number came from the Mac before it entered DFU mode, matched by its ECID; DFU mode itself doesn’t report one."
    }

    // MARK: Descriptor

    private func descriptorSection(_ descriptor: ParsedDescriptor) -> some View {
        Section {
            DisclosureGroup("USB Descriptor Fields (\(descriptor.fields.count))", isExpanded: $descriptorFieldsExpanded) {
                ForEach(descriptor.fields, id: \.self) { field in
                    LabeledContent(field.key) {
                        Text(field.value.isEmpty ? "—" : field.value)
                            .monospaced()
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    // MARK: Apple Business and Apple School Manager

    private var appleBusinessSection: some View {
        Section(appleBusiness.productName) {
            switch appleBusiness.state(forSerial: knownSerial) {
            case .notConfigured:
                EmptyView()

            case .incomplete(let message):
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                SettingsLink {
                    Text("Open Settings…")
                }

            case .unavailable(let reason):
                Text(reason)
                    .foregroundStyle(.secondary)

            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking up…")
                        .foregroundStyle(.secondary)
                }

            case .found(let record):
                appleBusinessRecordRows(record)

            case .notInOrganization:
                Label("This device isn’t in your \(appleBusiness.productName) organization.", systemImage: "questionmark.circle")
                    .foregroundStyle(.secondary)
                if !jamfSectionShowsRetry { retryButton }

            case .failed(let message):
                TintedLabel(message, systemImage: "xmark.octagon.fill", tint: .red)
                    .textSelection(.enabled)
                if !jamfSectionShowsRetry { retryButton }
            }
        }
    }

    @ViewBuilder
    private func appleBusinessRecordRows(_ record: AppleBusinessRecord) -> some View {
        let device = record.device
        // The serial number is in the Device section already.
        if let model = device.deviceModel {
            LabeledContent("Model", value: model)
        }
        if let family = AppleBusinessText.productFamily(device) {
            LabeledContent("Product Family", value: family)
        }
        LabeledContent("Status") {
            appleBusinessStatus(device)
        }
        if let problem = record.serverProblem {
            TintedLabel("The device management service couldn’t be read: \(problem)", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                .textSelection(.enabled)
        } else {
            LabeledContent("Device Management Service", value: record.mdmServerName ?? "None")
        }
        if let order = device.orderNumber {
            LabeledContent("Order Number", value: order)
        }
        if let source = AppleBusinessText.purchaseSource(device) {
            LabeledContent("Purchase Source", value: source)
        }
        if let added = device.addedToOrgDateTime.flatMap(ABM.date) {
            LabeledContent("Added", value: added.formatted(date: .abbreviated, time: .omitted))
        }
        if let problem = record.coverageProblem {
            TintedLabel("AppleCare couldn’t be read: \(problem)", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                .textSelection(.enabled)
        } else if record.coverage.isEmpty {
            LabeledContent("AppleCare", value: "No coverage listed")
        } else {
            ForEach(record.coverage) { coverage in
                LabeledContent(coverage.description ?? "AppleCare") {
                    Text(AppleBusinessText.coverage(coverage))
                        .foregroundStyle(coverage.isActive ? Color.primary : Color.secondary)
                }
            }
        }
        // Only when it holds something: in demo mode there is no link, and
        // Retry Lookup is usually in the Jamf section.
        if appleBusiness.portalURL != nil || !jamfSectionShowsRetry {
            HStack {
                if let url = appleBusiness.portalURL {
                    Link(destination: url) {
                        Label("Open in \(appleBusiness.productName)", systemImage: "arrow.up.forward.app")
                    }
                    .help("Opens \(appleBusiness.productName); search for the serial number there")
                }
                Spacer()
                if !jamfSectionShowsRetry { retryButton }
            }
        }
    }

    /// Green for Assigned only; Unassigned in orange (it can't enroll until
    /// it is assigned); Released and anything else neutral.
    private func appleBusinessStatus(_ device: ABM.OrgDevice) -> some View {
        let text = AppleBusinessText.status(device)
        return switch AppleBusinessText.statusKind(device) {
        case .assigned: TintedLabel(text, systemImage: "checkmark.seal.fill", tint: .green)
        case .unassigned: TintedLabel(text, systemImage: "exclamationmark.circle", tint: .orange)
        case .released: TintedLabel(text, systemImage: "xmark.seal", tint: .secondary)
        case .other: TintedLabel(text, systemImage: "questionmark.circle", tint: .secondary)
        }
    }

    // MARK: Jamf

    @ViewBuilder
    private var jamfSection: some View {
        Section(jamf.productName) {
            switch jamf.state(for: device) {
            case .notConfigured:
                Text(JamfLookupState.noConnectionText)
                    .foregroundStyle(.secondary)
                SettingsLink {
                    Text("Open Settings…")
                }

            case .unavailable(let reason):
                Text(reason)
                    .foregroundStyle(.secondary)

            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking up…")
                        .foregroundStyle(.secondary)
                }

            case .found(let record):
                jamfRecordRows(record)

            case .noMatch:
                Label("No matching device in \(jamf.productName).", systemImage: "questionmark.circle")
                    .foregroundStyle(.secondary)
                retryButton

            case .multipleMatches(let count):
                TintedLabel("\(count) devices match in \(jamf.productName) — the record is ambiguous.",
                            systemImage: "exclamationmark.triangle.fill", tint: .orange)
                retryButton

            case .failed(let message):
                TintedLabel(message, systemImage: "xmark.octagon.fill", tint: .red)
                    .textSelection(.enabled)
                retryButton
            }
        }
    }

    @ViewBuilder
    private func jamfRecordRows(_ record: JamfDeviceRecord) -> some View {
        if let name = record.name {
            LabeledContent("Jamf Name", value: name)
        }
        if let serial = record.serialNumber {
            CopyableRow(label: "Serial Number", value: serial, showsQR: true)
        }
        if let udid = record.udid {
            CopyableRow(label: "UDID", value: udid)
        }
        if let model = record.model {
            LabeledContent("Model", value: model + (record.modelIdentifier.map { " (\($0))" } ?? ""))
        }
        if let os = record.osVersion {
            LabeledContent("OS Version", value: os)
        }
        if let managed = record.managed {
            LabeledContent("Managed") {
                TintedLabel(managed ? "Managed" : "Unmanaged",
                            systemImage: managed ? "checkmark.seal.fill" : "xmark.seal", tint: managed ? .green : .secondary)
            }
        }
        if record.username != nil || record.realName != nil {
            LabeledContent("Assigned User") {
                VStack(alignment: .trailing) {
                    Text(record.realName ?? record.username ?? "")
                    if let username = record.username, record.realName != nil {
                        Text(username).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        AssetTagRow(record: record, device: device, jamf: jamf, isEditing: $editingAssetTag)

        if let date = record.lastInventoryDate {
            LabeledContent("Last Inventory Update",
                           value: date.formatted(date: .abbreviated, time: .shortened))
        }

        HStack {
            if let baseURL = jamf.webBaseURL, let url = record.webURL(baseURL: baseURL) {
                Link(destination: url) {
                    Label("Open in \(jamf.productName)", systemImage: "arrow.up.forward.app")
                }
            }
            Spacer()
            // Hidden while the asset tag is edited, as Device › Retry Lookup is dimmed.
            if !editingAssetTag {
                retryButton
            }
        }
    }

    /// The view's one Retry Lookup, for both lookups.
    private var retryButton: some View {
        Button {
            retryLookups()
        } label: {
            Label("Retry Lookup", systemImage: "arrow.clockwise")
        }
        .help(appleBusiness.isConfigured
              ? "Run the \(jamf.productName) and \(appleBusiness.productName) lookups again"
              : "Run the \(jamf.productName) lookup again")
    }
}

// MARK: - Asset tag row (editable)

struct AssetTagRow: View {
    let record: JamfDeviceRecord
    let device: USBDevice
    let jamf: JamfStore
    /// Shared with the detail view, which keeps Remove from List off meanwhile.
    @Binding var isEditing: Bool
    @State private var draft = ""
    @State private var saving = false
    @State private var errorMessage: String?

    var body: some View {
        LabeledContent("Asset Tag") {
            if isEditing {
                HStack(spacing: 6) {
                    TextField("Asset tag", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 180)
                        .onSubmit(save)
                        .disabled(saving)
                    if saving {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("Save", action: save)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Button("Cancel") {
                            isEditing = false
                            errorMessage = nil
                        }
                        .keyboardShortcut(.cancelAction)
                        .controlSize(.small)
                    }
                }
            } else {
                HStack(spacing: 6) {
                    Text(record.assetTag ?? "—")
                        .monospaced()
                        .foregroundStyle(record.assetTag == nil ? .secondary : .primary)
                        .textSelection(.enabled)
                    Button {
                        draft = record.assetTag ?? ""
                        errorMessage = nil
                        isEditing = true
                    } label: {
                        Image(systemName: "pencil")
                            .foregroundStyle(.secondary)
                            // a 28 × 28 pt target, the default control size on macOS
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Edit asset tag")
                    .accessibilityLabel("Edit Asset Tag")
                }
            }
        }
        // Rebuilt while the editor is open (the record was read again): start
        // from the saved tag, never from an empty field that would clear it.
        .onAppear {
            if isEditing { draft = record.assetTag ?? "" }
        }

        if let errorMessage {
            TintedLabel(errorMessage, systemImage: "xmark.octagon.fill", tint: .red)
                .font(.caption)
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        errorMessage = nil
        Task {
            if let error = await jamf.saveAssetTag(draft, record: record, for: device) {
                errorMessage = error
                VoiceOver.announce(error, important: true)
            } else {
                isEditing = false
                VoiceOver.announce("Asset tag saved")
            }
            saving = false
        }
    }
}

// MARK: - Announcements

/// Speaks a result that appears without focus moving to it (an action's
/// outcome, a save, a device arriving), in the words the screen shows.
enum VoiceOver {
    /// `important`: a failure, spoken before anything queued.
    static func announce(_ text: String, important: Bool = false) {
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = important ? .high : .default
        AccessibilityNotification.Announcement(announcement).post()
    }
}

// MARK: - Status text

/// A status or error line: the symbol carries the color, the text stays in
/// the primary color, so it's readable in light, dark and Increase Contrast
/// (red, orange or green text at caption size is below 4.5:1 on the window
/// background) and the meaning never rests on color alone.
struct TintedLabel: View {
    let text: String
    let systemImage: String
    let tint: Color

    init(_ text: String, systemImage: String, tint: Color) {
        self.text = text
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
        }
    }
}

// MARK: - Copyable value row

struct CopyableRow: View {
    let label: String
    let value: String
    /// Shows a QR button that pops up a scannable code of the value.
    var showsQR = false

    @State private var copied = false
    @State private var showingQR = false

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                Text(value)
                    .monospaced()
                    .textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                    copied = true
                    VoiceOver.announce("Copied \(label)")
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(copied ? .green : .secondary)
                        // a 28 × 28 pt target, the default control size on macOS
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Copy \(label)")
                .accessibilityLabel("Copy \(label)")
                .accessibilityValue(copied ? "Copied" : "")

                if showsQR {
                    Button {
                        showingQR = true
                    } label: {
                        Image(systemName: "qrcode")
                            .foregroundStyle(.secondary)
                            // a 28 × 28 pt target, the default control size on macOS
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Show \(label) as a scannable QR code")
                    .accessibilityLabel("Show \(label) as QR Code")
                    .popover(isPresented: $showingQR, arrowEdge: .bottom) {
                        QRCodeView(text: value, caption: label)
                    }
                }
            }
        }
    }
}

// MARK: - QR code popover

/// A scannable QR code containing exactly the raw value (no URL wrapper),
/// so handheld scanners read it as plain text.
struct QRCodeView: View {
    let text: String
    let caption: String

    var body: some View {
        VStack(spacing: 12) {
            if let image = Self.qrImage(for: text) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 220, height: 220)
                    .accessibilityLabel("QR code for \(caption)")
            } else {
                ContentUnavailableView("Couldn’t Generate QR Code", systemImage: "qrcode")
                    .frame(width: 220, height: 220)
            }
            Text(text)
                .font(.title3)
                .monospaced()
                .textSelection(.enabled)
        }
        .padding(20)
    }

    private static func qrImage(for string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        // Integer upscale keeps the modules pixel-crisp.
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

// MARK: - Confirmation for a running Mac

/// Restart or Enter DFU for a running Mac: it restarts at once, without
/// shutting down, so the alert names the Mac (model and serial number) and
/// says unsaved work is lost (decided by Jordy, 2026-12-14).
nonisolated enum RunningMacPowerAction: Equatable, Sendable {
    case restart
    case enterDFU

    func title(for device: USBDevice) -> String {
        switch self {
        case .restart: "Restart \(device.modelDisplayName)?"
        case .enterDFU: "Put \(device.modelDisplayName) into DFU mode?"
        }
    }

    func message(for device: USBDevice) -> String {
        let serial = device.serialNumber.map { "Serial number \($0)." } ?? "Serial number unknown."
        let what = switch self {
        case .restart: "The Mac restarts at once, without shutting down."
        case .enterDFU: "The Mac leaves macOS at once and restarts into DFU mode, without shutting down."
        }
        return "\(serial) \(what) If it’s in use, unsaved work is lost. An administrator password is needed."
    }

    var buttonTitle: String {
        switch self {
        case .restart: "Restart"
        case .enterDFU: "Enter DFU"
        }
    }
}

// MARK: - A confirmation without a default button

/// An alert where Return does nothing and Esc cancels: the HIG's answer for
/// an action people should read before confirming (Alerts › Buttons). An
/// AppKit alert, because a SwiftUI alert picks a default button by itself.
enum NoDefaultConfirmation {
    /// Attached to the key window, else on its own; `completion` gets true
    /// for the confirming button.
    static func present(title: String, message: String, confirmTitle: String,
                        completion: @escaping @MainActor (Bool) -> Void) {
        let alert = makeAlert(title: title, message: message, confirmTitle: confirmTitle)
        let handle: (NSApplication.ModalResponse) -> Void = { completion($0 == .alertFirstButtonReturn) }
        if let window = NSApp.keyWindow, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    /// The confirming button first (rightmost) and destructive, Cancel
    /// beside it; neither answers Return, Cancel answers Esc.
    static func makeAlert(title: String, message: String, confirmTitle: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        let confirm = alert.addButton(withTitle: confirmTitle)
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }
}

// MARK: - Which actions are possible

/// Which of a device's actions are offered (shown) and possible now, for the
/// detail view's buttons and the Device menu alike.
nonisolated struct DeviceActionAvailability: Equatable {
    /// Which buttons the device's mode shows.
    struct Offers: Equatable {
        var enterRecovery: Bool
        var bootToNormal: Bool
        var restart: Bool
        var enterDFU: Bool
        /// Restore and Revive.
        var restore: Bool
        var removeTrust: Bool

        /// A restoring device is offered nothing, a running Mac only Restart
        /// and Enter DFU (decided by Jordy, 2026-12-14).
        init(device: USBDevice) {
            let power = device.mode.offersPowerActions
            let other = device.mode.offersOtherUSBActions
            enterRecovery = other && device.mode == .normal && device.udid != nil
            bootToNormal = other && device.mode == .recovery
            restart = power
            enterDFU = power && device.mode != .dfu
            restore = other && device.mode.acceptsRestore
            removeTrust = other && device.mode == .normal && device.isTrusted
        }
    }

    var enterRecovery: Bool
    var bootToNormal: Bool
    var restart: Bool
    var enterDFU: Bool
    /// Restore and Revive.
    var restore: Bool
    var removeTrust: Bool
    var retryLookup: Bool
    var removeFromList: Bool

    /// - Parameters:
    ///   - busy: an action or a Restore/Revive runs, or (for the Device
    ///     menu) the Restore or Revive sheet is open.
    ///   - editingAssetTag: the asset tag editor is open.
    ///   - portRefusal: why the device's own USB-C port can't be reached
    ///     (`USBCPort`); nil when Restart and Enter DFU can go to it.
    init(device: USBDevice, busy: Bool, editingAssetTag: Bool, portRefusal: USBCPort.Refusal?,
         configuratorAvailable: Bool, jamfState: JamfLookupState, appleState: AppleBusinessLookupState? = nil) {
        let offers = Offers(device: device)
        let ready = device.isConnected && !busy
        // Offered for every device whose own port is known, whatever else is connected.
        let vdm = ready && portRefusal == nil
        enterRecovery = ready && offers.enterRecovery
        bootToNormal = ready && offers.bootToNormal
        restart = vdm && offers.restart
        enterDFU = vdm && offers.enterDFU
        restore = ready && offers.restore
            && Self.restoreUnavailableReason(device: device, configuratorAvailable: configuratorAvailable) == nil
        removeTrust = ready && offers.removeTrust && configuratorAvailable
        // Either lookup has an answer to repeat; Retry repeats both.
        let jamfRetry = switch jamfState {
        case .found, .noMatch, .multipleMatches, .failed: true
        case .notConfigured, .unavailable, .loading: false
        }
        let appleRetry = switch appleState {
        case .found, .notInOrganization, .failed: true
        case .notConfigured, .incomplete, .unavailable, .loading, nil: false
        }
        // Not while the asset tag editor is open: the lookup rebuilds the
        // row and would reopen the editor empty, and saving that clears the tag.
        retryLookup = (jamfRetry || appleRetry) && !editingAssetTag
        removeFromList = !device.isConnected && !editingAssetTag
    }

    /// Why Restore and Revive can't run for this device, or nil when they can.
    static func restoreUnavailableReason(device: USBDevice, configuratorAvailable: Bool) -> String? {
        if !configuratorAvailable { return Configurator.notInstalledHelp }
        if device.configuratorECID == nil { return "Apple Configurator hasn’t identified this device yet." }
        return nil
    }
}

// MARK: - Wrapping row

/// Lays its views out left to right and starts a new line when the next one
/// doesn't fit, so buttons are never cut off in a narrow window.
struct WrappingHStack: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let lines = Self.lines(widths: sizes.map(\.width), available: proposal.width ?? .infinity, spacing: spacing)
        var width: CGFloat = 0
        var height: CGFloat = 0
        for line in lines {
            let lineWidth: CGFloat = line.reduce(0) { $0 + sizes[$1].width } + spacing * CGFloat(line.count - 1)
            let lineHeight: CGFloat = line.reduce(0) { max($0, sizes[$1].height) }
            width = max(width, lineWidth)
            height += lineHeight
        }
        height += lineSpacing * CGFloat(max(lines.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        var y = bounds.minY
        for line in Self.lines(widths: sizes.map(\.width), available: bounds.width, spacing: spacing) {
            let height: CGFloat = line.reduce(0) { max($0, sizes[$1].height) }
            var x = bounds.minX
            for index in line {
                subviews[index].place(at: CGPoint(x: x, y: y + (height - sizes[index].height) / 2),
                                      proposal: ProposedViewSize(sizes[index]))
                x += sizes[index].width + spacing
            }
            y += height + lineSpacing
        }
    }

    /// The views on each line, by index: as many as fit in `available`, at
    /// least one per line (a view wider than the line gets a line of its own).
    nonisolated static func lines(widths: [CGFloat], available: CGFloat, spacing: CGFloat) -> [[Int]] {
        var lines: [[Int]] = []
        var lineWidth: CGFloat = 0
        for (index, width) in widths.enumerated() {
            if let last = lines.indices.last, lineWidth + spacing + width <= available {
                lines[last].append(index)
                lineWidth += spacing + width
            } else {
                lines.append([index])
                lineWidth = width
            }
        }
        return lines
    }
}

// MARK: - Device menu

/// The selected device's actions for the Device menu (`DeviceMenu`), from
/// its detail view. A nil action is dimmed in the menu.
struct DeviceMenuActions {
    var enterRecovery: (() -> Void)?
    var bootToNormal: (() -> Void)?
    var restart: (() -> Void)?
    var enterDFU: (() -> Void)?
    var restore: (() -> Void)?
    var revive: (() -> Void)?
    var removeTrust: (() -> Void)?
    var retryLookup: (() -> Void)?
    var removeFromList: (() -> Void)?
}

private struct DeviceActionsKey: FocusedValueKey {
    typealias Value = DeviceMenuActions
}

extension FocusedValues {
    var deviceActions: DeviceMenuActions? {
        get { self[DeviceActionsKey.self] }
        set { self[DeviceActionsKey.self] = newValue }
    }
}

/// The menu bar's Device menu: the selected device's actions, dimmed when
/// no device is selected or an action isn't possible now.
struct DeviceMenu: View {
    @FocusedValue(\.deviceActions) private var actions

    var body: some View {
        item("Enter Recovery", actions?.enterRecovery)
        item("Boot to Normal", actions?.bootToNormal)
        item("Restart", actions?.restart)
        item("Enter DFU", actions?.enterDFU)
        Divider()
        item("Restore…", actions?.restore)
        item("Revive…", actions?.revive)
        item("Remove Trust", actions?.removeTrust)
        Divider()
        item("Retry Lookup", actions?.retryLookup)
            .keyboardShortcut("r")
        item("Remove from List", actions?.removeFromList)
            .keyboardShortcut(.delete)
    }

    private func item(_ title: String, _ action: (() -> Void)?) -> some View {
        Button(title) { action?() }
            .disabled(action == nil)
    }
}
