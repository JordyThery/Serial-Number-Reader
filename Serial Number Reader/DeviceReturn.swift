import Foundation

/// What an action that reboots a device waits for: the same device (by
/// ECID) appearing again on USB in one of the expected modes.
nonisolated struct DeviceReturnExpectation: Equatable, Sendable {
    /// The device's ECID (normalized, 16 hex digits); nil when it was unknown
    /// before the action, so the return can't be matched to it.
    let ecid: String?
    /// The device's row before the action; a reboot gives it a new one.
    let previousID: UInt64?
    let modes: Set<DeviceMode>
    /// How long to watch.
    let timeout: Duration
    /// What the user reads when the device didn't come back.
    let notBackMessage: String
    /// The device may stay off USB although the command worked: a booted
    /// iPhone or iPad until it's unlocked, a Mac that starts up. Not coming
    /// back is then "sent, not confirmed", never a failure.
    var mayStayHidden = false
    /// The device's USB location ID before the action (a running Mac's
    /// Enter DFU): only to say, in an unconfirmed result, whether the device
    /// without an ECID appeared at the same place. Never makes a result green.
    var locationID: UInt32? = nil

    /// How long, in words, for the waiting message: "30 seconds", "2 minutes".
    var timeoutText: String {
        let seconds = timeout.components.seconds
        if seconds >= 60, seconds % 60 == 0 {
            let minutes = seconds / 60
            return minutes == 1 ? "1 minute" : "\(minutes) minutes"
        }
        return seconds == 1 ? "1 second" : "\(seconds) seconds"
    }

    /// The bar once the device is there: "is in DFU mode" after Enter DFU
    /// (it wasn't in DFU mode before, so it isn't "back"), "is back in
    /// Recovery mode" or "is back" after Restart or Restore.
    var arrivedText: String { modes == [.dfu] ? "is in DFU mode" : "is back\(modeText)" }

    /// The waiting text's end: "to appear in DFU mode" after Enter DFU,
    /// "to come back…" otherwise.
    var awaitedText: String { modes == [.dfu] ? "to appear in DFU mode" : "to come back\(modeText)" }

    /// The bar's title when it didn't come: "didn’t appear in DFU mode" after
    /// Enter DFU, "didn’t come back" otherwise.
    var missedText: String { modes == [.dfu] ? "didn’t appear in DFU mode" : "didn’t come back" }

    /// "in DFU mode", "in Recovery mode", or nothing for a device starting up.
    var modeText: String {
        if modes == [.dfu] { return " in DFU mode" }
        if modes == [.recovery] { return " in Recovery mode" }
        return ""
    }
}

/// How the watch ended.
nonisolated enum DeviceReturnResult: Equatable, Sendable {
    /// The same ECID is back in an expected mode.
    case back
    /// A device came back in an expected mode, but its ECID couldn't be read
    /// (or wasn't known before), so it can't be confirmed as the same one.
    case backUnconfirmed(String)
    /// Nothing came back in time.
    case notBack(String)
    /// Stop Waiting: the watch ended before the device came back.
    case stopped

    /// The note when a device in the expected mode showed no ECID.
    static let unconfirmedNote =
        "A device appeared in the expected mode, but its ECID couldn’t be read to confirm it’s the same device."
    /// The same, when it appeared at the Mac's own USB location.
    static let samePortNote =
        "Sent, not confirmed: a device appeared in DFU mode on the same USB port, but it reports no ECID, so the app can’t confirm it’s the same Mac."
    /// The same, at another USB location.
    static let otherPortNote =
        "Sent, not confirmed: a device appeared in DFU mode, but on another USB port and without an ECID, so it may not be the same Mac."
}

/// Watches the device list until the expected device is back, the time is
/// up, or the task is canceled (Stop Waiting).
@MainActor
struct DeviceReturnWatch {
    /// The rows as the sidebar lists them (the monitor's, or demo mode's).
    let devices: @MainActor () -> [USBDevice]
    /// How often the list is looked at.
    var interval: Duration = .milliseconds(500)
    /// How long a device without a readable ECID gets for Apple Configurator
    /// to identify it, before it counts as back but unconfirmed.
    var identifyGrace: Duration = .seconds(10)
    /// Cuts every watch short (tests); nil watches as long as expected.
    var maximumWait: Duration?

    /// The restore OS's product ID: inside the booted range, but a device
    /// passing through a restore, not one that has started up.
    nonisolated static let restoreOSProductID = 0x12AC

    /// What an unconfirmed return says: with the Mac's USB location known,
    /// whether a device without an ECID appeared at the same one.
    nonisolated static func note(for withoutECID: [USBDevice], _ expectation: DeviceReturnExpectation) -> String {
        guard let location = expectation.locationID else { return DeviceReturnResult.unconfirmedNote }
        return withoutECID.contains { $0.locationID == location }
            ? DeviceReturnResult.samePortNote : DeviceReturnResult.otherPortNote
    }

    /// The mode of a connected device with this ECID, when it's one of `modes`.
    func deviceMode(ofECID ecid: String, among modes: Set<DeviceMode>) -> DeviceMode? {
        guard let wanted = Configurator.normalizedECID(ecid) else { return nil }
        return devices().first { $0.isConnected && $0.normalizedECID == wanted && modes.contains($0.mode) }?.mode
    }

    func wait(for expectation: DeviceReturnExpectation, since start: Date) async -> DeviceReturnResult {
        let timeout = min(expectation.timeout, maximumWait ?? expectation.timeout)
        let polls = max(1, Int(timeout / interval))
        let gracePolls = max(1, Int(identifyGrace / interval))
        var unconfirmedSince: Int?
        var unconfirmedNote = DeviceReturnResult.unconfirmedNote
        for poll in 0...polls {
            if poll > 0 { try? await Task.sleep(for: interval) }
            if Task.isCancelled { return .stopped }
            let arrived = devices().filter {
                $0.isConnected && $0.id != expectation.previousID && $0.connectedAt >= start
                    && expectation.modes.contains($0.mode) && $0.productID != Self.restoreOSProductID
            }
            if let wanted = expectation.ecid {
                if arrived.contains(where: { $0.normalizedECID == wanted }) { return .back }
                // A device in the expected mode whose ECID isn't known (yet): give Configurator a moment.
                let withoutECID = arrived.filter { $0.normalizedECID == nil }
                if !withoutECID.isEmpty {
                    unconfirmedNote = Self.note(for: withoutECID, expectation)
                    unconfirmedSince = unconfirmedSince ?? poll
                    if let since = unconfirmedSince, poll - since >= gracePolls {
                        return .backUnconfirmed(unconfirmedNote)
                    }
                }
            } else if !arrived.isEmpty {
                return .backUnconfirmed("The device’s ECID wasn’t known before, so the device that came back can’t be confirmed as the same one.")
            }
        }
        if unconfirmedSince != nil { return .backUnconfirmed(unconfirmedNote) }
        return .notBack(expectation.notBackMessage)
    }
}

extension USBDevice {
    /// The ECID as 16 hex digits, from the descriptor, Apple Configurator or
    /// a modern UDID; nil when none of them has it.
    nonisolated var normalizedECID: String? { configuratorECID.flatMap(Configurator.normalizedECID) }
}

extension DeviceReturnExpectation {
    /// What a Restart that may have worked without the device showing up says.
    nonisolated static let unlockToSee = "Sent; unlock the device to see it again."
    /// A started-up Mac appears in Running mode only when it ends up as the
    /// USB device on the cable; when this Mac does, it isn't seen (checked by
    /// Jordy, 2026-12-14: whichever Mac is the USB device appears).
    nonisolated static let macMayBeHidden =
        " A Mac that has started up appears here in Running mode only when it ends up as the USB device on the cable."

    /// After Restart: Recovery stays in Recovery, DFU starts up (or lands in
    /// Recovery without an OS), a booted device starts up again, and a Mac
    /// (known, or possibly one) may start up into Running mode. A device that
    /// may start up can stay hidden (locked, or a Mac that is the USB host):
    /// not coming back is then not a failure.
    nonisolated static func restart(of device: USBDevice, timeout: Duration = .seconds(120)) -> Self {
        // In Recovery or DFU without a known model it may be a Mac.
        let mayBeMac = mayBeMac(device)
        // A running Mac is a Mac, also when its model isn't in the list.
        let isMac = device.modelInfo?.isMac == true || device.mode == .running
        var modes: Set<DeviceMode> = switch device.mode {
        case .recovery: [.recovery]
        case .dfu: [.normal, .recovery]
        case .normal: [.normal]
        // A running Mac starts up again.
        case .running: [.running]
        // Never reached: a restoring device gets no action (`modeRefusal`).
        case .restoring: []
        }
        if mayBeMac { modes.insert(.normal) }
        // A Mac that started up: Running with the same ECID counts as back.
        if isMac || mayBeMac { modes.insert(.running) }
        let mayStayHidden = modes.contains(.normal) || modes.contains(.running)
        let message = if isMac {
            "Sent; the Mac hasn’t appeared on USB within \(Self.words(timeout))." + macMayBeHidden
        } else if mayStayHidden {
            unlockToSee + (mayBeMac ? macMayBeHidden : "")
        } else {
            "The device hasn’t come back in Recovery mode within \(Self.words(timeout)). Check the device itself."
        }
        return Self(ecid: device.normalizedECID, previousID: device.id, modes: modes, timeout: timeout,
                    notBackMessage: message, mayStayHidden: mayStayHidden)
    }

    /// After Enter DFU: the device in DFU mode. Green only with the same ECID
    /// (current hardware shows none in DFU until Apple Configurator
    /// identifies it); a running Mac's USB location is kept for the note of
    /// an unconfirmed (orange) return. Not seen in DFU mode at all is failed:
    /// a Mac in DFU mode appears as Debug USB (seen 2026-12-14).
    nonisolated static func dfu(of device: USBDevice, timeout: Duration = .seconds(30)) -> Self {
        Self(ecid: device.normalizedECID, previousID: device.id, modes: [.dfu], timeout: timeout,
             notBackMessage: "The device didn’t appear in DFU mode within \(words(timeout)). Check the device; it may have restarted instead.",
             locationID: device.mode == .running ? device.locationID : nil)
    }

    /// After a Restore: the device started up (never the restore OS on its
    /// way, 0x12AC, in Restoring mode). A Mac (`isMac`) counts as back in
    /// Running mode with the same ECID; `mayBeMac`, a device in Recovery or
    /// DFU whose model isn't known, in Normal or Running mode. A Mac may stay
    /// out of sight (it may be the USB host): not coming back is then "not
    /// confirmed", never a failure.
    nonisolated static func restore(ecid: String, isMac: Bool = false, mayBeMac: Bool = false,
                                    timeout: Duration = .seconds(120)) -> Self {
        let modes: Set<DeviceMode> = isMac ? [.running] : mayBeMac ? [.normal, .running] : [.normal]
        let message = if isMac {
            "Apple Configurator finished, but the Mac hasn’t appeared on USB within \(words(timeout)).\(macMayBeHidden) The app can’t confirm it came back. Check the Mac itself."
        } else if mayBeMac {
            "Apple Configurator finished, but the device hasn’t appeared on USB within \(words(timeout)).\(macMayBeHidden) The app can’t confirm it came back. Check the device itself."
        } else {
            "Apple Configurator finished, but the device hasn’t appeared on USB in normal mode within \(words(timeout)). Check the device: it may still be starting up, or be stuck in Recovery mode."
        }
        return Self(ecid: Configurator.normalizedECID(ecid), previousID: nil, modes: modes, timeout: timeout,
                    notBackMessage: message, mayStayHidden: isMac || mayBeMac)
    }

    /// In Recovery or DFU without a known model: it may be a Mac.
    nonisolated static func mayBeMac(_ device: USBDevice) -> Bool {
        device.modelInfo == nil && (device.mode == .recovery || device.mode == .dfu)
    }

    /// The same expectation for the short watch after a missed reply.
    nonisolated func afterMissedReply(timeout: Duration = .seconds(30)) -> Self {
        Self(ecid: ecid, previousID: previousID, modes: modes, timeout: timeout,
             notBackMessage: mayStayHidden ? notBackMessage
                : "The device didn’t confirm the command and hasn’t come back within \(Self.words(timeout)). Check the device and try again if needed.",
             mayStayHidden: mayStayHidden, locationID: locationID)
    }

    private nonisolated static func words(_ timeout: Duration) -> String {
        Self(ecid: nil, previousID: nil, modes: [], timeout: timeout, notBackMessage: "").timeoutText
    }
}
