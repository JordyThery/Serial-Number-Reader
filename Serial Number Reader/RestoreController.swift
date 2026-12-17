import AppKit
import Foundation
import JTKit
import Observation
import os
import UserNotifications

/// Runs one Restore or Revive at a time through Apple Configurator and
/// publishes its progress. Shared app-wide: the progress banner, the quit
/// confirmation and the other device actions all consult it.
///
/// The start and the end of each job are "Action" entries in the activity
/// log, with the device's ECID for the masked export.
///
/// In demo mode a job runs only on the pretend iPhone and is simulated by
/// `DemoUSB`; `cfgutil` never runs (tested). Outside demo mode the pretend
/// iPhone is refused.
@MainActor
@Observable
final class RestoreController {

    struct Job: Equatable {
        enum Kind: Equatable {
            case restore
            case revive
        }

        enum State: Equatable {
            case running
            case succeeded
            case failed(String)
        }

        let kind: Kind
        /// The device as shown when the job started; the device itself
        /// reboots and reconnects several times while it runs.
        let deviceName: String
        let ecid: String
        /// File name of a chosen IPSW, nil for the latest version.
        let ipswName: String?
        let startedAt = Date.now
        var step = "Starting…"
        /// 0…1, or nil while the step has no measurable progress.
        var fraction: Double?
        var log: [String] = []
        var state: State = .running
        /// Said with success: e.g. the device came back but couldn't be
        /// confirmed as the same one, or a Mac, which can't be followed on USB.
        var note: String?
    }

    private(set) var job: Job?

    /// Says how a job ended when the app isn't in front; nothing by
    /// default (tests, previews). Set by the app.
    @ObservationIgnored var notifications = RestoreNotifications.none

    var isRunning: Bool { job?.state == .running }

    /// The kind of the current (or just finished) job a list row belongs to,
    /// if any. A restore or revive passes the device through Recovery and a
    /// restore OS, which appear as separate rows without a serial number.
    func jobKind(involving device: USBDevice) -> Job.Kind? {
        guard let job,
              let wanted = Configurator.normalizedECID(job.ecid),
              let ecid = device.configuratorECID,
              let have = Configurator.normalizedECID(ecid),
              wanted == have, device.connectedAt >= job.startedAt
        else { return nil }
        // Recovery/DFU stages stay labeled until the banner is dismissed; a
        // booted row only while running — afterwards it's the restored device.
        return device.mode != .normal || job.state == .running ? job.kind : nil
    }

    private let logger = Logger(subsystem: "be.jordythery.SerialNumberReader", category: "Restore")
    /// Where "Action" entries go; nil records nothing (previews).
    private let activityLog: ActivityLog?
    /// Runs the job; Apple Configurator by default, a fake in tests.
    private let run: @Sendable (Configurator.Operation, String) -> AsyncThrowingStream<ConfiguratorEvent, any Error>
    /// Demo mode's pretend iPhone; nil without demo mode.
    private let demo: DemoUSB?
    /// The app's USB actions: no job starts while one runs.
    weak var actions: DeviceActionController?
    /// Watches the device list after a Restore for the device to start up
    /// again; nil doesn't wait (previews and most tests). Set by the app.
    @ObservationIgnored var returnWatch: DeviceReturnWatch?

    /// After a Restore that cfgutil reported as done, the device is still in Recovery or DFU mode.
    nonisolated static func stillInDeviceMode(_ mode: DeviceMode) -> String {
        "Apple Configurator finished, but the device is still in \(mode == .dfu ? "DFU" : "Recovery") mode. Check the device and try again."
    }
    /// The step shown while waiting for the restored device: how long, as
    /// the bar after Restart says (decided by Jordy on 2026-12-14).
    nonisolated static func waitingStep(_ expectation: DeviceReturnExpectation) -> String {
        "Waiting up to \(expectation.timeoutText) for the device to start up"
    }
    /// Said with the result after Stop Waiting: Apple Configurator finished,
    /// the device wasn't seen yet. Not confirmed, never failed.
    nonisolated static let stoppedWaiting =
        "Apple Configurator finished, but the app stopped waiting before the device started up, so the restore isn’t confirmed. Check the device itself."

    /// Stop Waiting while the device is still on USB in Recovery or DFU mode.
    nonisolated static func stoppedWaitingInDeviceMode(_ mode: DeviceMode) -> String {
        "Apple Configurator finished, but the app stopped waiting while the device was still in \(mode == .dfu ? "DFU" : "Recovery") mode, so the restore isn’t confirmed. Check the device; it may need to be restored again."
    }

    /// The restore's last step runs: waiting for the device to start up.
    /// Stop Waiting (`stopWaiting`) is offered meanwhile.
    private(set) var isWaitingForDevice = false
    @ObservationIgnored private var deviceWaitTask: Task<DeviceReturnResult, Never>?

    /// Stop Waiting: ends the wait for the restored device now; the restore
    /// is recorded as done but not confirmed.
    func stopWaiting() {
        deviceWaitTask?.cancel()
    }


    /// The mode of the connected device with this ECID right now, nil when
    /// none is connected (`connectedMode(ofECID:among:)` over the device
    /// list). Asked right before a job starts, whatever the sheet showed: a
    /// device that left Recovery or DFU mode, or was unplugged, is refused.
    private let deviceMode: @MainActor (String) -> DeviceMode?

    /// - Parameter deviceMode: the mode of the connected device with an ECID
    ///   (the app: the monitor's list, demo mode's included). Required, so
    ///   no job can start without that check.
    init(activityLog: ActivityLog? = nil, demo: DemoUSB? = nil,
         deviceMode: @escaping @MainActor (String) -> DeviceMode?,
         run: @escaping @Sendable (Configurator.Operation, String) -> AsyncThrowingStream<ConfiguratorEvent, any Error>
            = { LiveUSBHardware().runConfigurator($0, ecid: $1) }) {
        self.activityLog = activityLog
        self.demo = demo
        self.deviceMode = deviceMode
        self.run = run
    }

    /// The mode of the connected row with this ECID, nil when none is
    /// connected. When rows disagree, one not in Recovery or DFU mode wins,
    /// so a doubtful case is refused.
    static func connectedMode(ofECID ecid: String, among devices: [USBDevice]) -> DeviceMode? {
        guard let wanted = Configurator.normalizedECID(ecid) else { return nil }
        let modes = devices.filter { $0.isConnected && $0.normalizedECID == wanted }.map(\.mode)
        return modes.first { !$0.acceptsRestore } ?? modes.first
    }

    /// The device is no longer connected when a job is asked for.
    nonisolated static let deviceGone =
        "The device is no longer connected. Connect it again in Recovery or DFU mode, then try again."
    /// The device is connected, but no longer in Recovery or DFU mode.
    nonisolated static let notInRecoveryOrDFU =
        "The device is no longer in Recovery or DFU mode. Restore and Revive work only in those modes. Put the device in Recovery or DFU mode again, then try again."

    /// Why a Restore or Revive can't start for a device in `mode` (nil: not
    /// connected), or nil when it can.
    nonisolated static func modeRefusal(_ mode: DeviceMode?) -> String? {
        guard let mode else { return deviceGone }
        return mode.acceptsRestore ? nil : notInRecoveryOrDFU
    }

    /// Why the last `start` was refused, for the sheet to show; nil after a start.
    private(set) var refusal: String?

    /// Starts a Restore or Revive for one device. Refused (nil, with the
    /// reason in `refusal`) while another job is running, for a device
    /// that doesn't belong to the current mode (a real one in demo mode, the
    /// pretend iPhone outside it), and for a device that isn't connected in
    /// Recovery or DFU mode at this moment.
    ///
    /// - Parameters:
    ///   - serialNumber: named in the activity log, when known.
    ///   - isMac: a Mac: back once it appears in Running mode; it may stay
    ///     out of sight, so not seeing it isn't a failure.
    ///   - mayBeMac: a device whose model isn't known, in Recovery or DFU: it
    ///     may be a Mac, so not seeing it after a Restore isn't a failure
    ///     (unless it's still on USB in Recovery or DFU mode).
    ///   - masked: more values to mask in the bug-report export, such as the
    ///     device's own name (`DeviceActionController.Target.masked`).
    @discardableResult
    func start(_ operation: Configurator.Operation, ecid: String, deviceName: String,
               serialNumber: String? = nil, isMac: Bool = false, mayBeMac: Bool = false,
               masked: [String] = []) -> Task<Void, Never>? {
        guard !isRunning else {
            refusal = "Another restore or revive is still running. Wait until it finishes, then try again."
            return nil
        }
        guard actions?.runningAction == nil else {
            refusal = "Another USB action is still running. Wait until it finishes, then try again."
            return nil
        }
        let simulated = demo?.isOn == true
        guard simulated == PretendIPhone.isPretend(ecid: ecid) else {
            logger.error("Restore refused: \(simulated ? "a real device in Demo Mode" : "the pretend iPhone outside Demo Mode", privacy: .public)")
            refusal = simulated ? PretendIPhone.realDeviceRefusal : PretendIPhone.refusal
            return nil
        }
        // Checked here, right before Apple Configurator starts, not only in
        // the sheet: the device may have left Recovery or DFU mode meanwhile.
        if let modeRefusal = Self.modeRefusal(deviceMode(ecid)) {
            logger.error("Restore refused: the device isn’t connected in Recovery or DFU mode")
            refusal = modeRefusal
            return nil
        }
        refusal = nil
        // The first Restore or Revive asks whether the app may notify; later
        // ones don't ask again. Not for the pretend iPhone: demo mode never
        // asks for a real permission or posts a notification.
        if !simulated { notifications.askPermission() }
        let stream = if simulated, let demo { demo.run(operation, ecid: ecid) } else { run(operation, ecid) }
        let demoNote: String? = simulated ? DeviceActionController.demoNote : nil
        let connection: String? = simulated ? "Demo" : nil
        func note(_ text: String?) -> String? {
            let joined = [text, demoNote].compactMap { $0 }.joined(separator: " ")
            return joined.isEmpty ? nil : joined
        }
        let kind: Job.Kind
        var ipswName: String?
        switch operation {
        case .restore(let ipsw):
            kind = .restore
            ipswName = ipsw?.lastPathComponent
        case .revive:
            kind = .revive
        }
        job = Job(kind: kind, deviceName: deviceName, ecid: ecid, ipswName: ipswName)
        append("Started \(kind == .restore ? "restore" : "revive") of \(deviceName)"
               + (ipswName.map { " with \($0)" } ?? ""))
        let named = serialNumber.map { "\(deviceName) (\($0))" } ?? deviceName
        // The ECID in both spellings: cfgutil's (`0x…`) and 16 hex digits.
        let devices = ([serialNumber, ecid, Configurator.normalizedECID(ecid)].compactMap { $0 } + masked)
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let verb = kind == .restore ? "restore" : "revive"
        activityLog?.recordAction("Started to \(verb) \(named) with Apple Configurator",
                                  note: note(kind == .restore ? "Firmware: \(ipswName ?? "the latest signed version")." : nil),
                                  service: "Apple Configurator", connection: connection, devices: devices)
        let started = ContinuousClock.now
        let startDate = Date.now
        // After a Restore, success only once the same device has started up
        // (not after a Revive: a device with a passcode stays off USB until unlocked).
        let expectation: DeviceReturnExpectation? = kind == .restore
            ? .restore(ecid: ecid, isMac: isMac, mayBeMac: mayBeMac) : nil
        func elapsed() -> TimeInterval {
            let duration = started.duration(to: .now)
            return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }

        // Keep the Mac awake: sleeping mid-restore would interrupt it.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: "Restoring a device with Apple Configurator")

        return Task {
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                for try await event in stream {
                    handle(event)
                }
                var confirmation: String?
                if let expectation, let returnWatch {
                    handle(.step(Self.waitingStep(expectation)))
                    // Its own task, so Stop Waiting ends the wait and nothing else.
                    let wait = Task { await returnWatch.wait(for: expectation, since: startDate) }
                    deviceWaitTask = wait
                    isWaitingForDevice = true
                    let result = await wait.value
                    isWaitingForDevice = false
                    deviceWaitTask = nil
                    switch result {
                    case .back: break
                    case .backUnconfirmed(let text): confirmation = text
                    case .notBack(let message):
                        guard expectation.mayStayHidden else { throw Configurator.Failure(message: message) }
                        // Not seen starting up may be a Mac out of sight; still on USB
                        // in Recovery or DFU mode is a restore that didn't work.
                        if let mode = returnWatch.deviceMode(ofECID: ecid, among: [.recovery, .dfu]) {
                            throw Configurator.Failure(message: Self.stillInDeviceMode(mode))
                        }
                        confirmation = message
                    case .stopped:
                        // Still on USB in Recovery or DFU mode is said too: the
                        // device may only be passing through, so not a failure.
                        confirmation = returnWatch.deviceMode(ofECID: ecid, among: [.recovery, .dfu])
                            .map(Self.stoppedWaitingInDeviceMode) ?? Self.stoppedWaiting
                    }
                }
                job?.state = .succeeded
                job?.fraction = 1
                job?.note = confirmation
                append(confirmation.map { "Completed. \($0)" } ?? "Completed")
                activityLog?.recordAction("\(kind == .restore ? "Restored" : "Revived") \(named) with Apple Configurator",
                                          note: note(confirmation), isWarning: confirmation != nil,
                                          service: "Apple Configurator", connection: connection,
                                          devices: devices, duration: elapsed())
                notifyIfInBackground(simulated: simulated)
            } catch {
                job?.state = .failed(error.localizedDescription)
                append("Failed: \(error.localizedDescription)")
                // cfgutil's message can name the device: private in the system log.
                logger.error("Restore failed: \(error.localizedDescription, privacy: .private)")
                activityLog?.recordAction("Couldn’t \(verb) \(named) with Apple Configurator",
                                          note: note(error.localizedDescription), failed: true,
                                          service: "Apple Configurator", connection: connection,
                                          devices: devices, duration: elapsed())
                notifyIfInBackground(simulated: simulated)
            }
        }
    }

    /// A job that ended while the app wasn't in front: a notification, as
    /// the banner says it (decided by Jordy on 2026-12-14).
    private func notifyIfInBackground(simulated: Bool) {
        guard !simulated, let job, job.state != .running, !notifications.isAppActive() else { return }
        notifications.post(job.title, job.detailText)
    }

    /// Clears a finished job's banner.
    func dismiss() {
        guard !isRunning else { return }
        job = nil
    }

    private func handle(_ event: ConfiguratorEvent) {
        switch event {
        case .step(let name):
            job?.step = name
            job?.fraction = nil
            append(name)
        case .stepComplete:
            break
        case .progress(let step, let fraction):
            if let step { job?.step = step }
            job?.fraction = fraction
        case .error(let message):
            append("Error: \(message)")
        case .finished:
            break
        }
    }

    private func append(_ line: String) {
        let time = Date.now.formatted(date: .omitted, time: .standard)
        job?.log.append("\(time)  \(line)")
    }
}

extension RestoreController.Job {
    /// The banner's title, and the notification's.
    var title: String {
        switch (kind, state) {
        case (.restore, .running): "Restoring \(deviceName)"
        case (.restore, .succeeded): "Restored \(deviceName)"
        case (.restore, .failed): "Restore of \(deviceName) failed"
        case (.revive, .running): "Reviving \(deviceName)"
        case (.revive, .succeeded): "Revived \(deviceName)"
        case (.revive, .failed): "Revive of \(deviceName) failed"
        }
    }

    /// The banner's line under the title, and the notification's text.
    var detailText: String {
        switch state {
        case .running:
            let percent = fraction.map { " · \(Int(($0 * 100).rounded()))%" } ?? ""
            return step + percent
        case .succeeded:
            if let note { return note }
            return kind == .restore
                ? "The device is back and shows Setup Assistant."
                : "The device restarts with its content in place."
        case .failed(let message):
            return message
        }
    }
}

// MARK: - Notifications

/// A Restore or Revive takes many minutes, and people switch to other work
/// meanwhile: when it ends while the app isn't in front, a notification says
/// how. Permission is asked at the first restore, never at launch.
struct RestoreNotifications {
    var isAppActive: @MainActor () -> Bool
    var askPermission: @MainActor () -> Void
    var post: @MainActor (_ title: String, _ body: String) -> Void

    /// Nothing asked, nothing posted: tests and previews.
    static let none = RestoreNotifications(isAppActive: { true }, askPermission: {}, post: { _, _ in })

    /// The Mac's notifications. Asking again does nothing once the person
    /// answered; a refusal simply means no notification.
    static let live = RestoreNotifications(
        isAppActive: { NSApplication.shared.isActive },
        askPermission: {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        },
        post: { title, body in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    )
}

// MARK: - IPSW files

/// What a chosen IPSW contains, from its build manifest.
nonisolated struct IPSWInfo: Equatable, Sendable {
    let productVersion: String
    let buildVersion: String
    let supportedProductTypes: [String]

    func supports(_ productType: String) -> Bool {
        supportedProductTypes.contains(productType)
    }

    /// Why this IPSW can't be used for the device, or nil when it supports
    /// it. With the model unknown nothing can be checked, so it's refused:
    /// the IPSW is checked before anything is erased, never left to cfgutil.
    func refusal(productType: String?, deviceName: String) -> String? {
        guard let productType else {
            return "The model of this device is unknown, so the IPSW couldn’t be checked. Use the latest available version instead."
        }
        guard supports(productType) else { return "This IPSW doesn’t support \(deviceName) (\(productType))." }
        return nil
    }

    /// Parses BuildManifest.plist.
    static func parse(manifest: [String: Any]) -> IPSWInfo? {
        guard let version = manifest["ProductVersion"] as? String,
              let build = manifest["ProductBuildVersion"] as? String
        else { return nil }
        return IPSWInfo(
            productVersion: version,
            buildVersion: build,
            supportedProductTypes: manifest["SupportedProductTypes"] as? [String] ?? []
        )
    }

    /// Reads the manifest from an IPSW (a zip archive) without extracting
    /// it. Blocking — call off the main thread.
    static func read(from url: URL) throws -> IPSWInfo {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", url.path, "BuildManifest.plist"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let manifest = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let info = parse(manifest: manifest)
        else { throw Configurator.Failure(message: "This file isn’t a readable IPSW.") }
        return info
    }
}

// MARK: - Signing status

/// Apple only installs firmware it still signs. Looks the status up in the
/// public ipsw.me data (sends only the model identifier and build), so a
/// restore that would be refused is caught before the device is erased.
/// Apple's signing server stays the final authority.
nonisolated enum FirmwareSigning {

    struct Firmware: Equatable, Sendable {
        let version: String
        let build: String
        let signed: Bool
    }

    /// What the pretend iPhone's Restore sheet shows in demo mode: the
    /// version it runs, as a made-up signed release, so demo mode never
    /// asks ipsw.me.
    static var demoLatest: Firmware {
        Firmware(version: PretendIPhone.sample?.osVersion ?? "27.0.1", build: PretendIPhone.build, signed: true)
    }

    /// Only a model identifier ("iPhone17,3") is sent to ipsw.me.
    static func isModelIdentifier(_ value: String) -> Bool {
        value.wholeMatch(of: #/[A-Za-z]+[0-9]+,[0-9]+/#) != nil
    }
    /// Only a build number ("25A0042", "22G100a") is sent to ipsw.me.
    static func isBuildNumber(_ value: String) -> Bool {
        value.wholeMatch(of: #/[0-9A-Za-z]{4,10}/#) != nil
    }

    /// A specific build's signing status, as far as ipsw.me knows it.
    enum Status: Equatable, Sendable {
        case signed
        case notSigned
        /// ipsw.me doesn't list the build (a beta, for one).
        case notListed
        /// ipsw.me couldn't be asked: offline, a timeout, a server error.
        case notChecked
    }

    /// Whether a specific build is signed for the model.
    /// - Parameter pretendDevice: the pretend iPhone (demo mode): no lookup, signed.
    static func isSigned(productType: String, build: String, pretendDevice: Bool = false) async -> Status {
        if pretendDevice { return .signed }
        // Nothing else than a model identifier and a build leaves the Mac.
        guard isModelIdentifier(productType), isBuildNumber(build),
              let url = URL(string: "https://api.ipsw.me/v4/ipsw/\(productType)/\(build)") else { return .notChecked }
        struct Response: Decodable { let signed: Bool }
        switch await answer(url) as Answer<Response> {
        case .value(let response): return response.signed ? .signed : .notSigned
        case .notFound: return .notListed
        case .unreachable: return .notChecked
        }
    }

    /// The newest signed release for the model; nil when unknown.
    /// - Parameter pretendDevice: the pretend iPhone (demo mode): no lookup, `demoLatest`.
    static func latestSigned(productType: String, pretendDevice: Bool = false) async -> Firmware? {
        if pretendDevice { return demoLatest }
        guard isModelIdentifier(productType), let url = URL(string: "https://api.ipsw.me/v4/device/\(productType)?type=ipsw") else { return nil }
        struct Response: Decodable {
            struct Entry: Decodable { let version: String; let buildid: String; let signed: Bool }
            let firmwares: [Entry]
        }
        guard let response: Response = await fetch(url) else { return nil }
        return response.firmwares
            .first { $0.signed }
            .map { Firmware(version: $0.version, build: $0.buildid, signed: true) }
    }

    private static func fetch<T: Decodable>(_ url: URL) async -> T? {
        if case .value(let value) = await answer(url) as Answer<T> { return value }
        return nil
    }

    private enum Answer<T> {
        case value(T)
        /// HTTP 404: ipsw.me doesn't list it.
        case notFound
        /// Anything else that isn't an answer.
        case unreachable
    }

    private static func answer<T: Decodable>(_ url: URL) async -> Answer<T> {
        // Under tests (the unit-test host, a sandbox run) no public lookups:
        // the answer is "unknown".
        guard !TestRun.isActive else { return .unreachable }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else { return .unreachable }
        if status == 404 { return .notFound }
        guard status == 200, let value = try? JSONDecoder().decode(T.self, from: data) else { return .unreachable }
        return .value(value)
    }
}
