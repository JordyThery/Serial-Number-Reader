import AppKit
import JTKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Restore sheet

/// Confirms a Restore: which device, which OS, and what will be lost.
struct RestoreSheet: View {
    let device: USBDevice
    /// Serial and Jamf name, when known, to make the device unmistakable.
    let serialNumber: String?
    let jamfName: String?
    let restore: RestoreController

    @Environment(\.dismiss) private var dismiss

    private enum Source: Hashable { case latest, ipsw }

    @State private var source: Source = .latest
    @State private var latest: FirmwareSigning.Firmware?
    @State private var ipswURL: URL?
    @State private var ipswInfo: IPSWInfo?
    @State private var ipswError: String?
    /// nil until checked.
    @State private var ipswSigned: FirmwareSigning.Status?
    @State private var checkingIPSW = false
    @State private var choosingIPSW = false
    @State private var refusal: String?

    private var productType: String? { device.modelInfo?.identifier }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Restore \(device.modelDisplayName)?")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            DeviceIdentityGrid(device: device, serialNumber: serialNumber, jamfName: jamfName)

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Version", selection: $source) {
                        Text(latestLabel).tag(Source.latest)
                        Text("Specific IPSW").tag(Source.ipsw)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()

                    if source == .ipsw {
                        HStack {
                            Text(ipswURL?.lastPathComponent ?? "No file chosen")
                                .foregroundStyle(ipswURL == nil ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Browse…", action: chooseIPSW)
                        }
                        ipswStatus
                    }
                }
                .padding(6)
            }

            if let modeRefusal = device.restoreModeRefusal {
                TintedLabel(modeRefusal, systemImage: "xmark.octagon.fill", tint: .red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                WarningLabel("All content and settings on the device are erased.")
                Text("Activation Lock stays in place. Devices enrolled through Automated Device Enrollment re-enroll in their device management service during setup. The first restore of a version downloads several GB. Keep the device connected and Serial Number Reader open until it finishes.")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)

            // the buttons stay at the bottom when the sheet is made taller
            Spacer(minLength: 0)
            HStack {
                Spacer()
                // No default button: Return does nothing, Esc cancels
                // (decided by Jordy on 2026-12-14).
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                // The system draws a destructive button and its dimmed state.
                Button("Erase & Restore", role: .destructive, action: startRestore)
                    .disabled(!canRestore)
            }
        }
        .padding(20)
        .announcesRestoreModeRefusal(device.restoreModeRefusal)
        // Resizable: wider for a long IPSW name, taller for larger text.
        .frame(minWidth: 460, idealWidth: 500, maxWidth: 900, maxHeight: .infinity, alignment: .topLeading)
        .background(ResizableSheetWindow())
        // Attached to the sheet, so the app's other windows stay usable.
        .fileImporter(isPresented: $choosingIPSW, allowedContentTypes: [UTType(filenameExtension: "ipsw") ?? .data]) { result in
            guard case .success(let url) = result else { return }
            // The previous file's result goes at once, with the new file:
            // the button never sees the new file with the old check.
            ipswInfo = nil
            ipswError = nil
            ipswSigned = nil
            checkingIPSW = true
            ipswURL = url
            Task { await checkIPSW(url) }
        }
        .fileDialogMessage("Choose an IPSW for \(device.modelDisplayName)")
        .task { await loadLatest() }
        .restoreRefusalAlert($refusal)
    }

    private var latestLabel: String {
        if let latest { return "Latest available (\(osName) \(latest.version))" }
        return "Latest available version"
    }

    private var osName: String {
        if productType?.hasPrefix("iPad") == true { return "iPadOS" }
        if let productType, ModelInfo(identifier: productType, marketingName: nil).isMac { return "macOS" }
        return "iOS"
    }

    @ViewBuilder
    private var ipswStatus: some View {
        if checkingIPSW {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking the IPSW…").foregroundStyle(.secondary)
            }
            .font(.caption)
        } else if let ipswError {
            TintedLabel(ipswError, systemImage: "xmark.octagon.fill", tint: .red)
                .font(.caption)
        } else if let info = ipswInfo {
            VStack(alignment: .leading, spacing: 2) {
                TintedLabel("\(osName) \(info.productVersion) (\(info.buildVersion)) — supports this device",
                            systemImage: "checkmark.circle.fill", tint: .green)
                switch ipswSigned {
                case .signed:
                    Label("Signed by Apple", systemImage: "checkmark.seal")
                        .foregroundStyle(.secondary)
                case .notSigned:
                    TintedLabel("No longer signed by Apple — the restore would fail", systemImage: "xmark.seal.fill", tint: .red)
                case .notListed:
                    Label("Signing status unknown (betas aren’t listed) — Apple decides when the restore starts",
                          systemImage: "questionmark.circle")
                        .foregroundStyle(.secondary)
                case .notChecked, nil:
                    Label("Signing status couldn’t be checked; check the internet connection — Apple decides when the restore starts",
                          systemImage: "questionmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
        }
    }

    private var canRestore: Bool {
        // Only while the device is still connected in Recovery or DFU mode;
        // the controller checks again when the restore starts.
        guard device.configuratorECID != nil, !restore.isRunning, device.restoreModeRefusal == nil else { return false }
        switch source {
        case .latest:
            return true
        case .ipsw:
            return ipswURL != nil && ipswInfo != nil && ipswError == nil && ipswSigned != .notSigned && !checkingIPSW
        }
    }

    private func loadLatest() async {
        guard let productType else { return }
        latest = await FirmwareSigning.latestSigned(productType: productType, pretendDevice: PretendIPhone.isPretend(device))
    }

    private func chooseIPSW() {
        choosingIPSW = true
    }

    /// Rejects an IPSW for another model or one Apple no longer signs before
    /// anything is erased. If another file is chosen while a check runs, the
    /// stale check's results are discarded.
    private func checkIPSW(_ url: URL) async {
        checkingIPSW = true
        ipswInfo = nil
        ipswError = nil
        ipswSigned = nil
        // Only the check for the currently chosen file may publish results.
        var isCurrent: Bool { ipswURL == url }
        defer { if isCurrent { checkingIPSW = false } }
        do {
            let info = try await BlockingWork.run { try IPSWInfo.read(from: url) }
            guard isCurrent else { return }
            if let refusal = info.refusal(productType: productType, deviceName: device.modelDisplayName) {
                ipswError = refusal
                return
            }
            guard let productType else { return }
            let signed = await FirmwareSigning.isSigned(productType: productType, build: info.buildVersion,
                                                       pretendDevice: PretendIPhone.isPretend(device))
            guard isCurrent else { return }
            ipswSigned = signed
            // Published last, together with the signing status, so the
            // restore button can't enable on a half-finished check.
            ipswInfo = info
        } catch {
            if isCurrent { ipswError = error.localizedDescription }
        }
    }

    private func startRestore() {
        guard let ecid = device.configuratorECID else { return }
        // A refused start keeps the sheet open and says why.
        if restore.start(.restore(ipsw: source == .ipsw ? ipswURL : nil),
                         ecid: ecid, deviceName: device.modelDisplayName, serialNumber: device.serialNumber,
                         isMac: device.modelInfo?.isMac == true,
                         mayBeMac: DeviceReturnExpectation.mayBeMac(device),
                         masked: DeviceActionController.Target(device).masked) != nil {
            dismiss()
        } else {
            refusal = restore.refusal ?? "The restore couldn’t start."
        }
    }
}

// MARK: - Revive sheet

struct ReviveSheet: View {
    let device: USBDevice
    let serialNumber: String?
    let jamfName: String?
    let restore: RestoreController

    @Environment(\.dismiss) private var dismiss
    @State private var refusal: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Revive \(device.modelDisplayName)?")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            DeviceIdentityGrid(device: device, serialNumber: serialNumber, jamfName: jamfName)

            Text("Reinstalls the latest version of the operating system and keeps the device’s content. If Revive doesn’t fix the device, a full restore may still be needed. Keep the device connected and Serial Number Reader open until it finishes.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let modeRefusal = device.restoreModeRefusal {
                TintedLabel(modeRefusal, systemImage: "xmark.octagon.fill", tint: .red)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // the buttons stay at the bottom when the sheet is made taller
            Spacer(minLength: 0)
            HStack {
                Spacer()
                // Revive keeps the device's content: it is the default button
                // (Return); Esc cancels (decided by Jordy on 2026-12-14).
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Revive") {
                    guard let ecid = device.configuratorECID else { return }
                    // A refused start keeps the sheet open and says why.
                    if restore.start(.revive, ecid: ecid, deviceName: device.modelDisplayName,
                                     serialNumber: device.serialNumber,
                                     masked: DeviceActionController.Target(device).masked) != nil {
                        dismiss()
                    } else {
                        refusal = restore.refusal ?? "The revive couldn’t start."
                    }
                }
                .keyboardShortcut(.defaultAction)
                // Only while the device is still connected in Recovery or
                // DFU mode; the controller checks again when the revive starts.
                .disabled(device.configuratorECID == nil || restore.isRunning || device.restoreModeRefusal != nil)
            }
        }
        .padding(20)
        .announcesRestoreModeRefusal(device.restoreModeRefusal)
        // Resizable, as the Restore sheet.
        .frame(minWidth: 420, idealWidth: 460, maxWidth: 900, maxHeight: .infinity, alignment: .topLeading)
        .background(ResizableSheetWindow())
        .restoreRefusalAlert($refusal)
    }
}

extension USBDevice {
    /// Why the Restore or Revive sheet can't go ahead for this row: it was
    /// unplugged or left Recovery or DFU mode (a device that changes mode
    /// gets a new row; the old one is marked disconnected). Nil when it can.
    var restoreModeRefusal: String? {
        RestoreController.modeRefusal(isConnected ? mode : nil)
    }
}

private extension View {
    /// VoiceOver hears the red line when it appears while the sheet is open
    /// (the device was unplugged or left Recovery or DFU mode), as people
    /// who see the screen see it and the dimmed button.
    func announcesRestoreModeRefusal(_ refusal: String?) -> some View {
        onChange(of: refusal) { _, new in
            if let new { AccessibilityNotification.Announcement(new).post() }
        }
    }

    /// Says why a Restore or Revive didn't start; the sheet stays open.
    func restoreRefusalAlert(_ refusal: Binding<String?>) -> some View {
        alert("Couldn’t Start", isPresented: Binding(get: { refusal.wrappedValue != nil },
                                                     set: { if !$0 { refusal.wrappedValue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(refusal.wrappedValue ?? "")
        }
    }
}

/// The identifiers that make the target device unmistakable.
private struct DeviceIdentityGrid: View {
    let device: USBDevice
    let serialNumber: String?
    let jamfName: String?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            row("Mode", device.mode.rawValue)
            if let ecid = device.ecid { row("ECID", ecid, mono: true) }
            if let serialNumber { row("Serial Number", serialNumber, mono: true) }
            if let jamfName { row("Jamf Name", jamfName) }
        }
        .font(.callout)
    }

    private func row(_ label: String, _ value: String, mono: Bool = false) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospaced(mono).textSelection(.enabled)
        }
    }
}

// MARK: - Progress banner

/// Shown at the top of the window while a Restore or Revive runs, and after
/// it ends until dismissed. Tied to the job rather than to a list row, since
/// the device reboots and reconnects several times along the way.
struct RestoreBanner: View {
    let restore: RestoreController

    @State private var showsLog = false

    var body: some View {
        if let job = restore.job {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    // The title says the same in words.
                    icon(for: job.state).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.title)
                            .font(.headline)
                        Text(job.detailText)
                            .font(.callout)
                            // the red icon beside it marks a failure; the text stays readable
                            .foregroundStyle(job.state.isFailure ? .primary : .secondary)
                            // A failure says what went wrong: never cut off.
                            // The running step keeps the bar steady.
                            .lineLimit(job.state.isFailure ? nil : 2)
                    }
                    Spacer()
                    // Steps without a measurable percentage get a spinner;
                    // an indeterminate bar draws as a stray dot on macOS.
                    if job.state == .running, job.fraction == nil {
                        ProgressView().controlSize(.small)
                    }
                    Button(showsLog ? "Hide Log" : "Show Log") { showsLog.toggle() }
                        .buttonStyle(.link)
                    // The last step, as the bar after Restart: the app can stop
                    // waiting; Apple Configurator has already finished.
                    if restore.isWaitingForDevice {
                        Button("Stop Waiting") { restore.stopWaiting() }
                            .help("Stop watching for the restored device; Apple Configurator has already finished")
                    }
                    if job.state != .running {
                        Button("Dismiss") { restore.dismiss() }
                    }
                }
                if job.state == .running, let fraction = job.fraction {
                    ProgressView(value: fraction)
                }
                if showsLog {
                    ScrollView {
                        Text(job.log.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)
                }
            }
            .padding(12)
            .background(.regularMaterial, in: .rect(cornerRadius: 10))
            .padding([.horizontal, .top], 12)
            // A restore takes minutes: VoiceOver hears how it ended.
            .onChange(of: job.state) { old, new in
                guard old == .running, new != .running else { return }
                AccessibilityNotification.Announcement("\(job.title). \(job.detailText)").post()
            }
        }
    }

    @ViewBuilder
    private func icon(for state: RestoreController.Job.State) -> some View {
        switch state {
        case .running:
            Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.blue)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }
}

private extension RestoreController.Job.State {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - Resizable sheet

/// Lets a sheet's window be resized by dragging its edges, within its
/// content's frame: a SwiftUI sheet's window isn't resizable by itself.
struct ResizableSheetWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowWatcher() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowWatcher: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.styleMask.insert(.resizable)
        }
    }
}
