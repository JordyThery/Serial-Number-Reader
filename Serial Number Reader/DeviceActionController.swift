import AppKit
import Foundation
import JTKit
import os

/// Runs the device power/mode actions shown in the detail pane:
///
/// - **Restart / Enter DFU** — USB-PD vendor-defined messages via the private
///   AppleHPM port-controller interface. Requires root, so the app re-launches
///   its own executable with `--vdm <action> --entry <hex>` through an administrator prompt,
///   after checking that the executable on disk is the signed app that runs.
///   The command goes to the selected device's own USB-C port (`USBCPort`):
///   the app checks the chain before the prompt and the root helper checks
///   it again itself; a device behind a hub or dock is refused. Afterwards the
///   app watches for the same device (by ECID) to come back in the expected
///   mode, and reports success only then (`DeviceReturnWatch`).
/// - **Enter Recovery** — lockdownd `EnterRecovery` over usbmuxd for a booted
///   device. No privileges required; on iOS 27 and later only over the
///   pairing of a Mac the device already trusts.
/// - **Boot to Normal** — iBoot `setenv auto-boot true` + `reboot` over USB
///   control requests for a Recovery-mode device. No privileges required.
/// - **Remove Trust** — removes this Mac's pairing with a booted device
///   through Apple Configurator.
///
/// A single instance is shared app-wide so only one action runs at a time,
/// and none while a Restore or Revive runs (`restore`).
///
/// Each action that ran writes an "Action" entry to the activity log, done or
/// failed, with the device's serial number, UDID and ECID for the masked
/// export. A canceled administrator prompt writes nothing: nothing happened.
///
/// In demo mode every action goes to `DemoUSB`'s pretend iPhone and is
/// simulated; nothing goes to the hardware, also for a real device (tested).
/// Outside demo mode the pretend iPhone is refused.
@MainActor
@Observable
final class DeviceActionController {

    enum Action: Equatable {
        case reboot
        case dfu
        case enterRecovery
        case bootNormal
        case removeTrust

        /// The activity log's words for it, done and failed.
        func summary(_ device: String, failed: Bool) -> String {
            switch (self, failed) {
            case (.reboot, false): "Restarted \(device) over USB"
            case (.reboot, true): "Couldn’t restart \(device) over USB"
            case (.dfu, false): "Put \(device) into DFU mode over USB"
            case (.dfu, true): "Couldn’t put \(device) into DFU mode over USB"
            case (.enterRecovery, false): "Put \(device) into Recovery mode over USB"
            case (.enterRecovery, true): "Couldn’t put \(device) into Recovery mode over USB"
            case (.bootNormal, false): "Booted \(device) out of Recovery mode over USB"
            case (.bootNormal, true): "Couldn’t boot \(device) out of Recovery mode over USB"
            case (.removeTrust, false): "Removed the trust between this Mac and \(device)"
            case (.removeTrust, true): "Couldn’t remove the trust between this Mac and \(device)"
            }
        }

        /// Sent, but the device wasn't seen to come back (a warning).
        func notConfirmedSummary(_ device: String) -> String {
            switch self {
            case .reboot: "Sent Restart to \(device); not confirmed"
            case .dfu: "Sent Enter DFU to \(device); not confirmed"
            default: summary(device, failed: false)
            }
        }

        /// The activity log's words when the command was sent but the device
        /// didn't come back.
        func notBackSummary(_ device: String) -> String {
            switch self {
            case .reboot: "Sent Restart to \(device), but it didn’t come back on USB"
            case .dfu: "Sent Enter DFU to \(device), but it didn’t appear in DFU mode"
            default: summary(device, failed: true)
            }
        }

        /// The button's name, e.g. for the spinner's VoiceOver label.
        var title: String {
            switch self {
            case .reboot: "Restart"
            case .dfu: "Enter DFU"
            case .enterRecovery: "Enter Recovery"
            case .bootNormal: "Boot to Normal"
            case .removeTrust: "Remove Trust"
            }
        }

        /// What carried it out, as the activity log's service.
        var service: String { self == .removeTrust ? "Apple Configurator" : "USB" }
    }

    /// The device an action is for, as the activity log names it.
    struct Target: Equatable, Sendable {
        /// e.g. "iPad Air (PLACEHOLDR01)".
        let name: String
        /// Serial number, UDID and ECID: which device it is.
        let identifiers: [String]
        /// Masked in the bug-report export: the identifiers, the ECID also in
        /// cfgutil's spelling (`0x…`, no leading zeros) and the device's own
        /// name, as cfgutil's messages can hold them.
        let masked: [String]

        init(name: String, identifiers: [String], masked: [String]? = nil) {
            self.name = name
            self.identifiers = identifiers
            self.masked = masked ?? identifiers
        }

        /// The same device: a shared identifier, or the same name when neither has one.
        func isSameDevice(as other: Target) -> Bool {
            if identifiers.isEmpty || other.identifiers.isEmpty { return name == other.name }
            return !Set(identifiers).isDisjoint(with: other.identifiers)
        }

        init(_ device: USBDevice) {
            let identifiers = [device.serialNumber, device.displayUDID, device.ecid].compactMap { $0 }
            name = device.serialNumber.map { "\(device.modelDisplayName) (\($0))" } ?? device.modelDisplayName
            self.identifiers = identifiers.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            // The device's name only when it isn't part of the model name
            // ("iPad" would mask every "iPad" in the log).
            let ownName = device.lockdownInfo?.deviceName.flatMap { name -> String? in
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty || device.modelDisplayName.localizedCaseInsensitiveContains(trimmed) ? nil : trimmed
            }
            let extra = [device.ecid.map(Configurator.cfgutilECID), ownName].compactMap { $0 }
            masked = (self.identifiers + extra).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        }
    }

    /// The action currently running, if any (drives button spinners).
    private(set) var runningAction: Action?
    /// Last human-readable error, shown transiently in the UI.
    private(set) var lastError: String?
    /// The device `lastError` is about: only its Actions section shows it.
    private(set) var lastErrorTarget: Target?
    /// The devices the app is waiting for after Restart or Enter DFU, and
    /// how each wait ended until it's dismissed (the bar above the details).
    /// A wait holds nothing up: other actions run meanwhile.
    private(set) var returnWaits: [ReturnWait] = []
    /// Watches the device list after Restart and Enter DFU; nil doesn't wait
    /// (previews and most tests). Set by the app.
    @ObservationIgnored var returnWatch: DeviceReturnWatch?
    /// How long a green "back" result stays before it closes by itself.
    /// Orange and red results stay until dismissed: they ask for something.
    @ObservationIgnored var backResultLifetime: Duration = .seconds(10)
    /// Results the pointer rests on, or whose Dismiss button has keyboard
    /// focus: they don't close by themselves meanwhile.
    @ObservationIgnored private(set) var heldWaits: Set<ReturnWait.ID> = []
    /// While VoiceOver runs, a green result stays until dismissed: moving
    /// to it and reading it can take longer than its few seconds
    /// (decided by Jordy on 2026-12-14). Made up in tests.
    @ObservationIgnored var isVoiceOverRunning: () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled }

    /// One device the app is waiting for, or how that wait ended.
    struct ReturnWait: Identifiable, Equatable {
        enum State: Equatable {
            case waiting
            /// Back in the expected mode.
            case back
            /// Done, with a note: back but not confirmed, or sent but not seen
            /// (a locked device, a Mac), or Stop Waiting. Orange, not failed.
            case notConfirmed(String)
            /// The device didn't come back where it should have.
            case failed(String)
        }

        let id = UUID()
        let action: Action
        let target: Target
        let expectation: DeviceReturnExpectation
        let simulated: Bool
        var state: State = .waiting

        /// "Waiting up to 30 seconds for iPhone 16 to appear in DFU mode".
        var waitingText: String {
            "Waiting up to \(expectation.timeoutText) for \(target.name) \(expectation.awaitedText)"
        }
    }
    /// The device that refused Enter Recovery because it doesn't trust this
    /// Mac; the Actions section shows trust and button-step guidance for it.
    private(set) var trustRequiredDeviceID: UInt64?

    /// What an action's work reports back. Created off the main actor.
    nonisolated enum Outcome: Sendable, Equatable {
        case done
        case failed(String)
        case trustRequired(deviceID: UInt64)
        /// The administrator prompt was canceled: nothing was done.
        case cancelled
        /// The VDM went out, but the device's reply was missed: it may
        /// already be rebooting.
        case replyMissed

        init(errorMessage: String?) {
            self = errorMessage.map(Outcome.failed) ?? .done
        }
    }

    /// The app's Restore and Revive: no action starts while one runs.
    weak var restore: RestoreController?

    /// Where "Action" entries go; nil records nothing (previews).
    private let activityLog: ActivityLog?
    /// The real devices: lockdown, iBoot, the VDMs and Apple Configurator.
    private let hardware: any USBHardware
    /// Demo mode's pretend iPhone; nil without demo mode.
    private let demo: DemoUSB?
    private let logger = Logger(subsystem: "be.jordythery.SerialNumberReader", category: "DeviceActions")

    /// The activity log's note on every simulated action.
    nonisolated static let demoNote = "Demo Mode: simulated, nothing was sent to a device."

    /// - Parameters:
    ///   - hardware: the real devices; a fake in tests.
    ///   - demo: demo mode's pretend iPhone; nil without demo mode.
    ///   - now: the clock for how long the Apple Configurator check is kept; a fake in tests.
    init(activityLog: ActivityLog? = nil, hardware: any USBHardware = LiveUSBHardware(), demo: DemoUSB? = nil,
         now: @escaping () -> Date = { .now }) {
        self.activityLog = activityLog
        self.hardware = hardware
        self.demo = demo
        self.now = now
    }

    /// Whether Restore, Revive and Remove Trust can run: Apple Configurator
    /// is installed, or demo mode simulates it. The disk is checked at most
    /// every few seconds, not on every redraw of the Actions section.
    var isConfiguratorAvailable: Bool {
        if demo?.isOn == true { return true }
        if let cached = configuratorCheck, now().timeIntervalSince(cached.at) < Self.configuratorCheckLifetime {
            return cached.available
        }
        let available = hardware.isConfiguratorAvailable
        configuratorCheck = (available, now())
        return available
    }

    nonisolated static let configuratorCheckLifetime: TimeInterval = 5
    @ObservationIgnored private var configuratorCheck: (available: Bool, at: Date)?
    @ObservationIgnored private let now: () -> Date

    /// The message when an action is refused because a Restore or Revive runs.
    nonisolated static let restoreRunning = "A restore or revive is running. Wait until it finishes, then try again."
    /// The message when a device reported no UDID (sidebar, detail and actions).
    nonisolated static let noUDID = "The device reported no UDID."
    /// The message when an action is asked for a device that is being restored.
    nonisolated static let noUSBActions = "Serial Number Reader sends nothing over USB to a device that is being restored."
    /// The message when another action than Restart or Enter DFU is asked for a running Mac.
    nonisolated static let runningMacPowerOnly = "A running Mac can only be restarted or put into DFU mode from here."

    /// Enter Recovery or Remove Trust asked for a device that isn't booted.
    nonisolated static func onlyStartedUp(_ action: Action) -> String {
        let name = if case .removeTrust = action { "Remove Trust" } else { "Enter Recovery" }
        return "\(name) works only for an iPhone or iPad that has started up normally."
    }
    /// Boot to Normal asked for a device that isn't in Recovery mode.
    nonisolated static let onlyInRecovery = "Boot to Normal works only for a device in Recovery mode."

    /// Why `action` isn't allowed in `mode`, or nil when it is. As exact as
    /// the buttons (`DeviceActionAvailability.Offers`): Enter Recovery and
    /// Remove Trust only in Normal mode, Boot to Normal only in Recovery.
    nonisolated static func modeRefusal(_ action: Action, mode: DeviceMode) -> String? {
        let power = action == .reboot || action == .dfu
        if power { return mode.offersPowerActions ? nil : noUSBActions }
        guard mode.offersOtherUSBActions else { return mode == .running ? runningMacPowerOnly : noUSBActions }
        switch action {
        case .enterRecovery, .removeTrust: return mode == .normal ? nil : onlyStartedUp(action)
        case .bootNormal: return mode == .recovery ? nil : onlyInRecovery
        case .reboot, .dfu: return nil
        }
    }

    /// Where an action for `device` goes: the pretend iPhone while demo mode
    /// is on, the hardware otherwise. Nil, with the reason shown, when the
    /// device doesn't belong there: a real device in demo mode (it isn't
    /// listed, but never reaches the hardware either), or the pretend iPhone
    /// outside demo mode.
    /// An action the device's mode doesn't offer is refused too, before
    /// anything else (decided by Jordy, 2026-12-14): a restoring device gets
    /// none, a running Mac only Restart and Enter DFU. The buttons and the
    /// Device menu already leave them out.
    private func simulator(for device: USBDevice, _ action: Action) -> (demo: DemoUSB?, allowed: Bool) {
        if let refusal = Self.modeRefusal(action, mode: device.mode) {
            fail(refusal, for: Target(device))
            return (nil, false)
        }
        let isPretend = PretendIPhone.isPretend(device)
        if let demo, demo.isOn {
            if isPretend { return (demo, true) }
            fail(PretendIPhone.realDeviceRefusal, for: Target(device))
            return (nil, false)
        }
        if isPretend {
            fail(PretendIPhone.refusal, for: Target(device))
            return (nil, false)
        }
        return (nil, true)
    }

    // MARK: - Actions

    /// Force-restarts the connected device via USB-PD (admin prompt), on its
    /// own USB-C port; waits for it to come back (a Mac in Running mode).
    func restart(device: USBDevice) {
        sendVDM(.reboot, "reboot", to: device, expecting: .restart(of: device)) { await $0.restart() }
    }

    /// Reboots the connected device into DFU mode via USB-PD (admin prompt),
    /// on its own USB-C port; waits for it to come back in DFU mode.
    func enterDFU(device: USBDevice) {
        sendVDM(.dfu, "dfu", to: device, expecting: .dfu(of: device)) { await $0.enterDFU() }
    }

    /// Why Restart and Enter DFU can't go to this device now, or nil. Reads
    /// the IORegistry (no privileges); the pretend iPhone is always reachable.
    /// The detail view asks every few seconds, not while drawing.
    func portRefusal(for device: USBDevice) -> USBCPort.Refusal? {
        if PretendIPhone.isPretend(device) { return nil }
        if case .failure(let refusal) = hardware.usbCPort(forEntryID: device.id) { return refusal }
        return nil
    }

    private func sendVDM(_ action: Action, _ command: String, to device: USBDevice,
                         expecting expectation: DeviceReturnExpectation?,
                         demoWork: @escaping @MainActor (DemoUSB) async -> Outcome) {
        let route = simulator(for: device, action)
        guard route.allowed else { return }
        if let demo = route.demo {
            return simulate(action, for: Target(device), expecting: expectation) { await demoWork(demo) }
        }
        // The same check as the dimmed buttons, once more before the password is asked.
        if case .failure(let refusal) = hardware.usbCPort(forEntryID: device.id) {
            fail(refusal.message, for: Target(device))
            return
        }
        let hardware = hardware
        let entryID = device.id
        start(action, for: Target(device), expecting: expectation) {
            hardware.runPrivilegedVDM(command, deviceEntryID: entryID)
        }
    }

    /// Asks a booted device to reboot into Recovery mode via lockdownd —
    /// unpaired where allowed, otherwise over the Mac's trusted connection.
    func enterRecovery(device: USBDevice) {
        // Before the identifier checks below, so the mode's reason is shown.
        if let refusal = Self.modeRefusal(.enterRecovery, mode: device.mode) {
            fail(refusal, for: Target(device))
            return
        }
        guard let udid = device.udid else {
            fail(Self.noUDID, for: Target(device))
            return
        }
        let route = simulator(for: device, .enterRecovery)
        guard route.allowed else { return }
        if let demo = route.demo { return simulate(.enterRecovery, for: Target(device)) { await demo.enterRecovery() } }
        let deviceID = device.id
        let hardware = hardware
        start(.enterRecovery, for: Target(device)) {
            do {
                try hardware.enterRecovery(udid: udid)
                return .done
            } catch Usbmux.Failure.trustRequired {
                return .trustRequired(deviceID: deviceID)
            }
        }
    }

    /// Boots a Recovery-mode device back to normal (auto-boot true + reboot).
    func bootToNormal(device: USBDevice) {
        let route = simulator(for: device, .bootNormal)
        guard route.allowed else { return }
        if let demo = route.demo { return simulate(.bootNormal, for: Target(device)) { await demo.bootToNormal() } }
        let entryID = device.id
        let hardware = hardware
        start(.bootNormal, for: Target(device)) {
            Outcome(errorMessage: hardware.sendRecoveryCommands(
                ["setenv auto-boot true", "saveenv", "reboot"],
                toRegistryEntryID: entryID
            ))
        }
    }

    /// Removes the pairing between this Mac and a booted device, on both
    /// sides, through Apple Configurator. `onSuccess` runs on the main actor.
    func removeTrust(device: USBDevice, onSuccess: @escaping @MainActor () -> Void) {
        // Before the identifier checks below, so the mode's reason is shown.
        if let refusal = Self.modeRefusal(.removeTrust, mode: device.mode) {
            fail(refusal, for: Target(device))
            return
        }
        guard let ecid = device.configuratorECID else {
            fail("This device’s ECID is unknown, so its trust can’t be removed here.", for: Target(device))
            return
        }
        let route = simulator(for: device, .removeTrust)
        guard route.allowed else { return }
        if let demo = route.demo {
            return simulate(.removeTrust, for: Target(device), onSuccess: onSuccess) { await demo.removeTrust() }
        }
        let hardware = hardware
        start(.removeTrust, for: Target(device), onSuccess: onSuccess) {
            try hardware.unpair(ecid: ecid)
            return .done
        }
    }

    // MARK: - Execution

    /// Runs blocking `work` off the main thread, publishes its outcome and
    /// records it. Waits for the outcome, so tests can check what was recorded.
    @discardableResult
    func start(_ action: Action, for target: Target, expecting expectation: DeviceReturnExpectation? = nil,
               onSuccess: (@MainActor () -> Void)? = nil,
               work: @escaping @Sendable () throws -> Outcome) -> Task<Void, Never>? {
        perform(action, for: target, simulated: false, expecting: expectation, onSuccess: onSuccess) {
            do {
                // Its own threads: the work blocks (sockets, USB, the password prompt).
                return try await BlockingWork.run(work)
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }

    /// Runs a simulated action on the pretend iPhone; recorded as simulated.
    private func simulate(_ action: Action, for target: Target, expecting expectation: DeviceReturnExpectation? = nil,
                          onSuccess: (@MainActor () -> Void)? = nil,
                          work: @escaping @MainActor () async -> Outcome) {
        perform(action, for: target, simulated: true, expecting: expectation, onSuccess: onSuccess, work: work)
    }

    /// The last action's task, so tests can wait for it.
    @ObservationIgnored private(set) var currentTask: Task<Void, Never>?

    @discardableResult
    private func perform(_ action: Action, for target: Target, simulated: Bool,
                         expecting expectation: DeviceReturnExpectation?, onSuccess: (@MainActor () -> Void)?,
                         work: @escaping @MainActor () async -> Outcome) -> Task<Void, Never>? {
        guard runningAction == nil else { return nil }
        if restore?.isRunning == true {
            fail(Self.restoreRunning, for: target)
            return nil
        }
        runningAction = action
        lastError = nil
        lastErrorTarget = nil
        trustRequiredDeviceID = nil
        // A new action on a device replaces its earlier result in the bar.
        removeWaits { $0.state != .waiting && $0.target.isSameDevice(as: target) }
        let started = ContinuousClock.now
        let startDate = Date.now
        let task = Task {
            var outcome = await work()
            // The command went out: the device is watched for on its own, and
            // the app is free for other devices meanwhile. After a missed
            // reply, a short watch instead of a failure.
            if let expectation, let watch = returnWatch {
                let watched: DeviceReturnExpectation? = switch outcome {
                case .done: expectation
                case .replyMissed: expectation.afterMissedReply()
                default: nil
                }
                if let watched {
                    runningAction = nil
                    watchForReturn(action, target, watched, simulated: simulated, since: startDate, started: started,
                                   watch: watch, onSuccess: onSuccess)
                    return
                }
            }
            if outcome == .replyMissed {
                outcome = .failed(VDMToolReplyMissed + " Check whether the device restarted.")
            }
            let duration = Self.seconds(since: started)
            switch outcome {
            case .done:
                record(action, target, failed: false, note: note(nil, simulated), simulated: simulated, duration: duration)
                onSuccess?()
                // Nothing else on screen says it went out.
                VoiceOver.announce(action.summary(target.name, failed: false))
            case .failed(let message):
                // The message can hold a UDID or the device's reply: private.
                logger.error("\(String(describing: action), privacy: .public) failed: \(message, privacy: .private)")
                // The log keeps the technical line; the screen says it plainly, with a next step.
                record(action, target, failed: true, note: note(message, simulated), simulated: simulated, duration: duration)
                fail(USBErrorText.plain(message), for: target)
            case .trustRequired(let deviceID):
                record(action, target, failed: true, note: note("The device doesn’t trust this Mac.", simulated),
                       simulated: simulated, duration: duration)
                trustRequiredDeviceID = deviceID
                VoiceOver.announce(Self.trustRequiredText, important: true)
            case .cancelled, .replyMissed:
                break
            }
            runningAction = nil
        }
        currentTask = task
        return task
    }

    /// Shows `message` under `target`'s actions, and says it to VoiceOver.
    private func fail(_ message: String, for target: Target) {
        lastError = message
        lastErrorTarget = target
        VoiceOver.announce(message, important: true)
    }

    /// The first line of the detail view's trust guidance.
    nonisolated static let trustRequiredText = "On iOS 27 and later, Enter Recovery only works from a Mac this device trusts."

    /// The last green result's closing, so tests can wait for it.
    @ObservationIgnored private(set) var closingTask: Task<Void, Never>?
    /// The last wait's task, so tests can wait for it.
    @ObservationIgnored private(set) var currentWaitTask: Task<Void, Never>?
    @ObservationIgnored private var waitTasks: [UUID: Task<Void, Never>] = [:]

    /// Watches for the device after the command, then records how it ended:
    /// back (done), not confirmed (a warning, never a failure: sent but not
    /// seen, or Stop Waiting), or not back where it had to be (failed).
    private func watchForReturn(_ action: Action, _ target: Target, _ expectation: DeviceReturnExpectation,
                                simulated: Bool, since startDate: Date, started: ContinuousClock.Instant,
                                watch: DeviceReturnWatch, onSuccess: (@MainActor () -> Void)?) {
        let wait = ReturnWait(action: action, target: target, expectation: expectation, simulated: simulated)
        returnWaits.append(wait)
        let task = Task {
            let result = await watch.wait(for: expectation, since: startDate)
            let duration = Self.seconds(since: started)
            let state: ReturnWait.State
            switch result {
            case .back:
                state = .back
                record(action, target, failed: false, note: note(nil, simulated), simulated: simulated, duration: duration)
                onSuccess?()
            case .backUnconfirmed(let text):
                state = .notConfirmed(text)
                recordNotConfirmed(action, target, text, simulated: simulated, duration: duration)
            case .stopped:
                let text = "Sent; stopped waiting before the device came back."
                state = .notConfirmed(text)
                recordNotConfirmed(action, target, text, simulated: simulated, duration: duration)
            case .notBack(let message) where expectation.mayStayHidden:
                state = .notConfirmed(message)
                recordNotConfirmed(action, target, message, simulated: simulated, duration: duration)
            case .notBack(let message):
                state = .failed(message)
                record(action, target, failed: true, note: note(message, simulated), simulated: simulated,
                       duration: duration, summary: action.notBackSummary(target.name))
            }
            if let index = returnWaits.firstIndex(where: { $0.id == wait.id }) { returnWaits[index].state = state }
            waitTasks[wait.id] = nil
            if state == .back { closingTask = Task { await closeWhenSeen(wait.id) } }
        }
        waitTasks[wait.id] = task
        currentWaitTask = task
    }

    /// A green result closes by itself after `backResultLifetime`, and not
    /// while the pointer rests on it or its Dismiss button has keyboard
    /// focus (`holdWait`), nor while VoiceOver runs.
    private func closeWhenSeen(_ id: ReturnWait.ID) async {
        try? await Task.sleep(for: backResultLifetime)
        // Ends as soon as the row is gone (dismissed, or replaced by a new action).
        while heldWaits.contains(id) || isVoiceOverRunning(), returnWaits.contains(where: { $0.id == id }) {
            try? await Task.sleep(for: .milliseconds(500))
        }
        heldWaits.remove(id)
        returnWaits.removeAll { $0.id == id && $0.state == .back }
    }

    /// The pointer rests on a result or its Dismiss button has keyboard
    /// focus (true), or neither any more (false).
    func holdWait(_ id: ReturnWait.ID, _ held: Bool) {
        if held { heldWaits.insert(id) } else { heldWaits.remove(id) }
    }

    /// Stop Waiting: ends the wait now; recorded as sent, not confirmed.
    func stopWaiting(_ id: ReturnWait.ID) {
        waitTasks[id]?.cancel()
    }

    /// Takes a finished wait's result away; a running one is stopped first.
    func dismissWait(_ id: ReturnWait.ID) {
        if returnWaits.first(where: { $0.id == id })?.state == .waiting { return stopWaiting(id) }
        removeWaits { $0.id == id }
    }

    /// Takes rows out of the bar, and their pointer hold with them: a row
    /// removed from under the pointer is never told the pointer left.
    private func removeWaits(where shouldRemove: (ReturnWait) -> Bool) {
        for wait in returnWaits where shouldRemove(wait) { heldWaits.remove(wait.id) }
        returnWaits.removeAll(where: shouldRemove)
    }

    private func note(_ text: String?, _ simulated: Bool) -> String? {
        guard simulated else { return text }
        return [text, Self.demoNote].compactMap { $0 }.joined(separator: " ")
    }

    private nonisolated static func seconds(since started: ContinuousClock.Instant) -> TimeInterval {
        let elapsed = started.duration(to: .now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    /// Sent, but not seen to arrive: a warning entry, never a failure.
    private func recordNotConfirmed(_ action: Action, _ target: Target, _ text: String, simulated: Bool,
                                    duration: TimeInterval) {
        activityLog?.recordAction(action.notConfirmedSummary(target.name), note: note(text, simulated), isWarning: true,
                                  service: action.service, connection: simulated ? "Demo" : nil,
                                  devices: target.masked, duration: duration)
    }

    private func record(_ action: Action, _ target: Target, failed: Bool, note: String?, simulated: Bool,
                        duration: TimeInterval, summary: String? = nil) {
        activityLog?.recordAction(summary ?? action.summary(target.name, failed: failed), note: note, failed: failed,
                                  service: action.service, connection: simulated ? "Demo" : nil,
                                  devices: target.masked, duration: duration)
    }

    /// Done, failed with a message, or canceled at the authorization prompt
    /// (cancellation is intentionally silent, and not recorded).
    nonisolated static func runPrivilegedVDM(_ action: String, deviceEntryID: UInt64) -> Outcome {
        switch executeViaAppleScript(PrivilegedVDM.commandArguments(action: action, deviceEntryID: deviceEntryID)) {
        case .success: .done
        case .cancelled: .cancelled
        case .replyMissed: .replyMissed
        case .failure(let message): .failed(message)
        }
    }

    nonisolated enum RunResult: Sendable, Equatable {
        case success
        case cancelled
        /// The helper's exit 6: sent, but the device's reply was missed.
        case replyMissed
        case failure(String)
    }

    /// Uses `osascript … with administrator privileges` to run our own binary
    /// as root with `--vdm <action> --entry <hex>`. A single OS password
    /// prompt authorizes it. Before the prompt, the executable on disk must
    /// be the signed app that is running. After the password, as root, the
    /// app is copied into a new folder only root can open, the copy is
    /// checked against the running app's own code requirement, and only the
    /// copy runs (`rootShellCommand`): a binary swapped while the password
    /// dialog was open is never run as root.
    private nonisolated static func executeViaAppleScript(_ arguments: [String]) -> RunResult {
        // Second safeguard behind LiveUSBHardware: no administrator prompt, no VDM under tests.
        if let refusal = USBGuard.shared.refusal(for: "administrator prompt for \(arguments.prefix(2).joined(separator: " "))") {
            return .failure(refusal)
        }
        // Only the forms the root side accepts; nothing else reaches the shell.
        guard let parsed = PrivilegedVDM.parse(arguments) else { return .failure("Unknown arguments.") }
        guard let executablePath = Bundle.main.executablePath else { return .failure(unverifiedApp) }
        if let refusal = signatureRefusal(executable: executablePath, bundle: Bundle.main.bundleURL) {
            return .failure(refusal)
        }
        guard let requirement = ownRequirementText() else { return .failure(unverifiedApp) }
        let shellCommand = rootShellCommand(bundle: Bundle.main.bundleURL.path,
                                            executableName: URL(fileURLWithPath: executablePath).lastPathComponent,
                                            requirement: requirement, arguments: arguments)
        // Without a prompt the system asks on behalf of "osascript" and says
        // nothing about why. A constant sentence: nothing from outside goes in.
        let prompt = parsed.action == "dfu"
            ? "Serial Number Reader needs an administrator password to put the selected device into DFU mode over its USB-C port."
            : "Serial Number Reader needs an administrator password to restart the selected device over its USB-C port."
        let appleScriptSource = """
        do shell script "\(escapedForAppleScript(shellCommand))" with prompt "\(prompt)" with administrator privileges
        """
        do {
            let result = try ProcessOutput.run(URL(fileURLWithPath: "/usr/bin/osascript"), ["-e", appleScriptSource])
            return runResult(status: result.status, errorText: result.errorText)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// What osascript's exit status and error output mean.
    nonisolated static func runResult(status: Int32, errorText: String) -> RunResult {
        if status == 0 { return .success }
        // osascript ends with "(-128)" when the user cancels the authorization dialog.
        if errorText.contains("(-128)") || errorText.contains("User canceled") { return .cancelled }
        if errorText.contains(VDMToolReplyMissed) { return .replyMissed }
        let message = helperMessage(errorText)
        return .failure(message.isEmpty ? "The command failed (exit \(status))." : message)
    }

    /// The root helper's own sentence: its last line, without osascript's
    /// words around it ("0:214: execution error: … (5)").
    nonisolated static func helperMessage(_ errorText: String) -> String {
        var text = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let prefix = text.range(of: #"^\d+:\d+: execution error: "#, options: .regularExpression) {
            text.removeSubrange(prefix)
        }
        if let code = text.range(of: #"\s*\(-?\d+\)$"#, options: .regularExpression) {
            text.removeSubrange(code)
        }
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.last ?? ""
    }

    /// The root side's exit code when the copy of the app didn't pass the
    /// check: nothing ran and nothing was sent.
    nonisolated static let copyRefusedExitCode: Int32 = 7
    /// Said when the root side refused the copy of the app.
    nonisolated static let copyUnverified =
        "Serial Number Reader couldn’t verify its own app after the administrator password, so nothing was sent. Reinstall the app and try again."

    /// The shell command that runs as root, after the password. It copies the
    /// app into a new folder in /private/var/tmp that only root can open
    /// (`mktemp -d`: mode 0700), checks the copy with `codesign --strict
    /// --deep` against `requirement` (the running app's own designated
    /// requirement), and runs only the copy's executable with `arguments`;
    /// the folder is removed afterwards. Nobody but root can change the copy
    /// between the check and the run. Anything that fails exits
    /// `copyRefusedExitCode` with `copyUnverified`, before the helper runs.
    nonisolated static func rootShellCommand(bundle: String, executableName: String, requirement: String,
                                             arguments: [String]) -> String {
        let refuse = "{ echo \(shellQuoted(copyUnverified)) >&2; exit \(copyRefusedExitCode); }"
        let copy = "\"$d/App.app\""
        let executable = "\"$d/App.app/Contents/MacOS/\"" + shellQuoted(executableName)
        return [
            "d=$(/usr/bin/mktemp -d /private/var/tmp/SerialNumberReader.XXXXXX) || \(refuse)",
            "if /usr/bin/ditto --noextattr --noqtn --noacl \(shellQuoted(bundle)) \(copy)"
                + " && /usr/bin/codesign --verify --strict --deep -R \(shellQuoted("=" + requirement)) \(copy) 2>/dev/null"
                + " && [ -f \(executable) ] && [ ! -L \(executable) ]; then "
                + ([executable] + arguments.map(shellQuoted)).joined(separator: " ") + "; s=$?;"
                + " else echo \(shellQuoted(copyUnverified)) >&2; s=\(copyRefusedExitCode); fi",
            "/bin/rm -rf \"$d\"",
            "exit $s",
        ].joined(separator: "; ")
    }

    /// The running app's designated requirement as text, for the root side's
    /// check of its copy; nil when it can't be read.
    nonisolated static func ownRequirementText() -> String? {
        var running: SecCode?
        var runningStatic: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &runningStatic) == errSecSuccess, let runningStatic,
              SecCodeCopyDesignatedRequirement(runningStatic, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else { return nil }
        return text as String
    }

    nonisolated static let unverifiedApp =
        "Serial Number Reader couldn’t verify its own app on disk, so it won’t ask for an administrator password. Reinstall the app and try again."

    /// Nil when the app bundle on disk is valid and meets the running app's
    /// own code requirement (same signer and identifier, or for a locally
    /// signed build the same code), and `executable` is its executable;
    /// otherwise the message to show.
    nonisolated static func signatureRefusal(executable: String, bundle: URL) -> String? {
        var running: SecCode?
        var runningStatic: SecStaticCode?
        var requirement: SecRequirement?
        var onDisk: SecStaticCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &runningStatic) == errSecSuccess, let runningStatic,
              SecCodeCopyDesignatedRequirement(runningStatic, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(bundle as CFURL, [], &onDisk) == errSecSuccess, let onDisk,
              SecStaticCodeCheckValidity(onDisk, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
        else { return unverifiedApp }
        // The executable that would run as root must be the bundle's own.
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(onDisk, [], &info) == errSecSuccess,
              let main = (info as? [String: Any])?[kSecCodeInfoMainExecutable as String] as? URL,
              main.resolvingSymlinksInPath().path == URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        else { return unverifiedApp }
        return nil
    }

    nonisolated static func shellQuoted(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Escape a string to live inside an AppleScript double-quoted literal.
    private nonisolated static func escapedForAppleScript(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
