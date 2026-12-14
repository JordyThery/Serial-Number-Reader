import Foundation
import JTKit
import Testing
@testable import Serial_Number_Reader

/// After Restart, Enter DFU and Restore the app reports success only once
/// the same device (by ECID) is back in the expected mode.
@MainActor
@Suite("Waiting for the same device to come back")
struct DeviceReturnTests {
    /// Placeholder identifiers only.
    private nonisolated static let ecid = "001A2B3C4D5E6F70"
    private nonisolated static let otherECID = "00F0E0D0C0B0A090"

    private static func booted(id: UInt64 = 0x1000_0A01, ecid: String = ecid, at date: Date = .now) -> USBDevice {
        USBDevice(id: id, mode: .normal, productID: 0x12A8, usbProductName: "iPhone", descriptor: nil,
                  udid: "00008140-\(ecid)", modelInfo: nil, connectedAt: date)
    }

    private static func dfu(id: UInt64, ecid: String?, at date: Date = .now) -> USBDevice {
        var device = USBDevice(id: id, mode: .dfu, productID: 0x1881, usbProductName: "Debug USB", descriptor: nil,
                               udid: nil, modelInfo: nil, connectedAt: date)
        if let ecid {
            device.configurator = ConfiguratorDevice(ecid: Configurator.cfgutilECID(ecid), udid: nil, deviceType: nil, locationID: nil)
        }
        return device
    }

    private static func recovery(id: UInt64, ecid: String, at date: Date = .now) -> USBDevice {
        USBDevice(id: id, mode: .recovery, productID: 0x1281, usbProductName: "Apple Mobile Device (Recovery Mode)",
                  descriptor: DescriptorParser.parse("CPID:8140 BDID:08 ECID:\(ecid) SRNM:[PLACEHOLDR07]"),
                  udid: nil, modelInfo: nil, connectedAt: date)
    }

    /// A running Mac (Running mode): the ECID from the IORegistry.
    private static func running(id: UInt64, ecid: String = ecid, at date: Date = .now,
                                modelInfo: ModelInfo? = ModelInfo(identifier: "Mac15,12", marketingName: nil)) -> USBDevice {
        var device = USBDevice(id: id, mode: .running, productID: 0x1905, usbProductName: "Mac", descriptor: nil,
                               udid: nil, modelInfo: modelInfo, locationID: macLocation, connectedAt: date)
        device.usbSerialNumber = "PLACEHOLDM02"
        device.registryECID = ecid
        return device
    }

    /// The USB location ID of the port the running Mac is on (made up).
    private nonisolated static let macLocation: UInt32 = 0x0010_0000

    /// A "Debug USB" device in DFU mode without an ECID, at a USB location.
    private static func debugUSB(id: UInt64, location: UInt32?, at date: Date = .now) -> USBDevice {
        USBDevice(id: id, mode: .dfu, productID: 0x1881, usbProductName: "Debug USB", descriptor: nil,
                  udid: nil, modelInfo: nil, locationID: location, connectedAt: date)
    }

    /// The same Mac in the restore OS (Restoring mode, 0x12AC).
    private static func restoringMac(id: UInt64, ecid: String = ecid, at date: Date = .now) -> USBDevice {
        var device = USBDevice(id: id, mode: .restoring, productID: 0x12AC, usbProductName: "Mac", descriptor: nil,
                               udid: "00008122-\(ecid)", modelInfo: nil, connectedAt: date)
        device.registryECID = ecid
        return device
    }

    /// A Mac in Recovery mode whose model is known.
    private static func knownMacInRecovery(id: UInt64, ecid: String = ecid) -> USBDevice {
        USBDevice(id: id, mode: .recovery, productID: 0x1281, usbProductName: "Recovery",
                  descriptor: DescriptorParser.parse("CPID:8122 BDID:30 ECID:\(ecid)"), udid: nil,
                  modelInfo: ModelInfo(identifier: "Mac15,12", marketingName: nil), connectedAt: .distantPast)
    }

    /// A watch over a list the test changes; tiny intervals.
    private final class List { var devices: [USBDevice] = [] }
    private func watch(_ list: List) -> DeviceReturnWatch {
        DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5), identifyGrace: .milliseconds(50))
    }

    @Test("The same ECID back in the expected mode counts; the old row, another device or another mode don't")
    func sameDeviceBack() async {
        let list = List()
        let start = Date.now
        let before = Self.booted(at: start.addingTimeInterval(-60))
        let expectation = DeviceReturnExpectation.dfu(of: before, timeout: .milliseconds(200))
        #expect(expectation.ecid == Self.ecid)

        // Only the old row, another device in DFU, and the same device in Recovery: not back.
        list.devices = [before, Self.dfu(id: 2, ecid: Self.otherECID), Self.recovery(id: 3, ecid: Self.ecid)]
        #expect(await watch(list).wait(for: expectation, since: start) == .notBack(expectation.notBackMessage))

        // A row from before the action doesn't count either.
        list.devices = [Self.dfu(id: 4, ecid: Self.ecid, at: start.addingTimeInterval(-1))]
        #expect(await watch(list).wait(for: expectation, since: start) == .notBack(expectation.notBackMessage))

        // Disconnected rows don't count.
        var gone = Self.dfu(id: 5, ecid: Self.ecid)
        gone.isConnected = false
        list.devices = [gone]
        #expect(await watch(list).wait(for: expectation, since: start) == .notBack(expectation.notBackMessage))

        list.devices = [before, Self.dfu(id: 6, ecid: Self.ecid)]
        #expect(await watch(list).wait(for: expectation, since: start) == .back)
    }

    @Test("It keeps watching until the device appears")
    func appearsLater() async {
        let list = List()
        let start = Date.now
        let expectation = DeviceReturnExpectation.restart(of: Self.recovery(id: 1, ecid: Self.ecid), timeout: .seconds(5))
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))
            list.devices = [Self.recovery(id: 7, ecid: Self.ecid)]
        }
        #expect(await watch(list).wait(for: expectation, since: start) == .back)
    }

    @Test("A device in the expected mode without a readable ECID is back, but not confirmed")
    func unconfirmed() async {
        let list = List()
        let start = Date.now
        list.devices = [Self.dfu(id: 8, ecid: nil)]
        let result = await watch(list).wait(for: .dfu(of: Self.booted(), timeout: .seconds(5)), since: start)
        #expect(result == .backUnconfirmed(DeviceReturnResult.unconfirmedNote))

        // Before the action the ECID wasn't known (an older device): any device in the mode, unconfirmed.
        let older = USBDevice(id: 9, mode: .normal, productID: 0x12A8, usbProductName: "iPhone", descriptor: nil,
                              udid: "0123456789abcdef0123456789abcdef01234567", modelInfo: nil, connectedAt: .distantPast)
        let expectation = DeviceReturnExpectation.dfu(of: older, timeout: .seconds(5))
        #expect(expectation.ecid == nil)
        guard case .backUnconfirmed = await watch(list).wait(for: expectation, since: start) else {
            Issue.record("Expected an unconfirmed return")
            return
        }
    }

    @Test("After a Restore, the restore OS on its way (product ID 0x12AC) isn't the device being back")
    func restoreOSIsNotBack() async {
        let list = List()
        let start = Date.now
        let expectation = DeviceReturnExpectation.restore(ecid: "0x1A2B3C4D5E6F70", timeout: .milliseconds(100))
        // The restore OS: booted range, same ECID, connected after the restore started.
        let restoreOS = USBDevice(id: 20, mode: .normal, productID: 0x12AC, usbProductName: "iPhone", descriptor: nil,
                                  udid: "00008140-\(Self.ecid)", modelInfo: nil, connectedAt: .now)
        list.devices = [restoreOS]
        #expect(await watch(list).wait(for: expectation, since: start) == .notBack(expectation.notBackMessage))
        // The device started up: another booted product ID.
        list.devices = [restoreOS, Self.booted(id: 21, at: .now)]
        #expect(await watch(list).wait(for: expectation, since: start) == .back)
    }

    @Test("The expected modes per action")
    func expectedModes() {
        #expect(DeviceReturnExpectation.restart(of: Self.booted()).modes == [.normal])
        // Without a known model it may be a Mac, which starts up instead (a known model: see restartNotSeenIsNotAFailure).
        #expect(DeviceReturnExpectation.restart(of: Self.recovery(id: 1, ecid: Self.ecid)).modes == [.recovery, .normal, .running])
        #expect(DeviceReturnExpectation.restart(of: Self.dfu(id: 1, ecid: Self.ecid)).modes == [.normal, .recovery, .running])
        // A known Mac: Running counts too, and not seeing it is never a failure.
        #expect(DeviceReturnExpectation.restart(of: Self.knownMacInRecovery(id: 1)).modes == [.recovery, .running])
        #expect(DeviceReturnExpectation.restart(of: Self.knownMacInRecovery(id: 1)).mayStayHidden)
        #expect(DeviceReturnExpectation.restore(ecid: "0x1A2B3C4D5E6F70", isMac: true).modes == [.running])
        #expect(DeviceReturnExpectation.restore(ecid: "0x1A2B3C4D5E6F70", mayBeMac: true).modes == [.normal, .running])
        // No mode includes Restoring: the restore stage never counts.
        #expect(!DeviceReturnExpectation.restart(of: Self.dfu(id: 1, ecid: Self.ecid)).modes.contains(.restoring))
        #expect(DeviceReturnExpectation.dfu(of: Self.booted()).modes == [.dfu])
        #expect(DeviceReturnExpectation.dfu(of: Self.booted()).timeout == .seconds(30))
        #expect(DeviceReturnExpectation.restore(ecid: "0x1A2B3C4D5E6F70").modes == [.normal])
        #expect(DeviceReturnExpectation.restore(ecid: "0x1A2B3C4D5E6F70").ecid == Self.ecid)
        #expect(DeviceReturnExpectation.dfu(of: Self.booted(), timeout: .seconds(90)).afterMissedReply().timeout == .seconds(30))
        #expect(DeviceReturnExpectation.dfu(of: Self.booted()).timeoutText == "30 seconds")
        #expect(DeviceReturnExpectation.restart(of: Self.booted()).timeoutText == "2 minutes")
        #expect(DeviceReturnExpectation.restart(of: Self.booted()).mayStayHidden)
    }

    // MARK: The actions

    private func controller(_ hardware: TrapHardware, _ list: List, log: ActivityLog) -> DeviceActionController {
        let actions = DeviceActionController(activityLog: log, hardware: hardware)
        actions.returnWatch = watch(list)
        // Whatever the Mac running the tests has on.
        actions.isVoiceOverRunning = { false }
        return actions
    }

    @Test("Enter DFU succeeds only once the device is back in DFU mode, and fails clearly when it isn't")
    func enterDFUWaits() async throws {
        let hardware = TrapHardware()
        let list = List()
        let log = ActivityLog()
        let actions = controller(hardware, list, log: log)
        let device = Self.booted(at: .distantPast)

        // Nothing comes back (the 30 seconds cut short for the test).
        actions.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .milliseconds(100))
        actions.enterDFU(device: device)
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.last?.state == .failed(DeviceReturnExpectation.dfu(of: device).notBackMessage))
        #expect(log.entries.contains { $0.detail.hasPrefix("Sent Enter DFU to") && $0.isFailure })

        // It comes back.
        actions.returnWatch = watch(list)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(30))
            list.devices = [Self.dfu(id: 11, ecid: Self.ecid)]
        }
        actions.enterDFU(device: device)
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.last?.state == .back)
        #expect(actions.lastError == nil)
        #expect(log.entries.contains { $0.detail.hasPrefix("Put ") && !$0.isFailure })
        #expect(hardware.calls.filter { $0.hasPrefix("VDM dfu") }.count == 2)
        // Dismiss takes a finished result away.
        let ids = actions.returnWaits.map(\.id)
        ids.forEach(actions.dismissWait)
        #expect(actions.returnWaits.isEmpty)
    }

    @Test("While the app waits for a restarted device, other devices can be used; the wait says how long")
    func waitDoesNotBlock() async throws {
        let hardware = TrapHardware()
        let list = List()
        let actions = controller(hardware, list, log: ActivityLog())
        actions.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5))
        actions.restart(device: Self.booted(id: 0x1000_0A01, at: .distantPast))
        await actions.currentTask?.value
        // The command went out; the wait runs on its own.
        #expect(actions.runningAction == nil)
        #expect(actions.returnWaits.first?.state == .waiting)
        #expect(actions.returnWaits.first?.waitingText.hasPrefix("Waiting up to 2 minutes for ") == true)
        // Another device meanwhile.
        actions.enterDFU(device: Self.recovery(id: 0x1000_0B02, ecid: Self.otherECID, at: .distantPast))
        await actions.currentTask?.value
        #expect(hardware.calls.contains("VDM dfu 10000b02"))
        #expect(actions.returnWaits.count == 2)
        #expect(actions.returnWaits.last?.waitingText.contains("up to 30 seconds") == true)
        #expect(actions.returnWaits.last?.waitingText.hasSuffix("in DFU mode") == true)
        // Stop Waiting on both: sent, not confirmed.
        for wait in actions.returnWaits { actions.stopWaiting(wait.id) }
        await actions.currentWaitTask?.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(actions.returnWaits.allSatisfy {
            if case .notConfirmed = $0.state { true } else { false }
        })
    }

    @Test("A restarted device that stays off USB (locked, or a Mac) is sent, not confirmed: orange, never failed")
    func restartNotSeenIsNotAFailure() async throws {
        let hardware = TrapHardware()
        let list = List()
        let log = ActivityLog()
        let actions = controller(hardware, list, log: log)
        actions.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .milliseconds(50))

        actions.restart(device: Self.booted(at: .distantPast))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.last?.state == .notConfirmed(DeviceReturnExpectation.unlockToSee))
        #expect(actions.lastError == nil)
        #expect(log.entries.last?.isFailure == false)
        #expect(log.entries.last?.isWarning == true)
        #expect(log.entries.last?.detail.hasSuffix("not confirmed") == true)

        // A device in DFU whose model isn't known may be a Mac: the same, with a word about Macs.
        let unknownDFU = Self.dfu(id: 0x1000_0C03, ecid: Self.otherECID, at: .distantPast)
        #expect(DeviceReturnExpectation.restart(of: unknownDFU).mayStayHidden)
        actions.restart(device: unknownDFU)
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.last?.state
                == .notConfirmed(DeviceReturnExpectation.unlockToSee + DeviceReturnExpectation.macMayBeHidden))
        #expect(!log.entries.contains { $0.isFailure })

        // A known iPhone in Recovery stays in Recovery: not coming back there is a failure.
        let known = USBDevice(id: 0x1000_0D04, mode: .recovery, productID: 0x1281, usbProductName: "Recovery",
                              descriptor: DescriptorParser.parse("CPID:8140 BDID:08 ECID:\(Self.ecid)"), udid: nil,
                              modelInfo: ModelInfo(identifier: "iPhone10,1", marketingName: nil), connectedAt: .distantPast)
        #expect(!DeviceReturnExpectation.restart(of: known).mayStayHidden)
        #expect(DeviceReturnExpectation.restart(of: known).modes == [.recovery])
    }

    @Test("A green result dismissed while the pointer rests on it leaves no hold and no polling behind")
    func dismissedWhileHeld() async throws {
        let list = List()
        let actions = controller(TrapHardware(), list, log: ActivityLog())
        actions.backResultLifetime = .milliseconds(20)
        list.devices = [Self.dfu(id: 32, ecid: Self.ecid, at: .now.addingTimeInterval(5))]

        actions.enterDFU(device: Self.booted(at: .distantPast))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        let held = try #require(actions.returnWaits.last)
        #expect(held.state == .back)
        // The pointer rests on it, then Dismiss removes it: the view is never told the pointer left.
        actions.holdWait(held.id, true)
        actions.dismissWait(held.id)
        #expect(!actions.heldWaits.contains(held.id))
        // The closing task ends instead of polling for the rest of the launch.
        await actions.closingTask?.value
        #expect(actions.heldWaits.isEmpty)
    }

    @Test("A green result closes by itself, not while the pointer rests on it; orange and red stay")
    func greenClosesByItself() async throws {
        let list = List()
        let actions = controller(TrapHardware(), list, log: ActivityLog())
        actions.backResultLifetime = .milliseconds(50)
        list.devices = [Self.dfu(id: 31, ecid: Self.ecid, at: .now.addingTimeInterval(5))]

        // Held by the pointer: still there after its time.
        actions.enterDFU(device: Self.booted(at: .distantPast))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        let held = try #require(actions.returnWaits.last)
        #expect(held.state == .back)
        actions.holdWait(held.id, true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(actions.returnWaits.contains { $0.id == held.id })
        // Let go: it closes.
        actions.holdWait(held.id, false)
        await actions.closingTask?.value
        #expect(!actions.returnWaits.contains { $0.id == held.id })

        // Orange (sent, not seen) stays.
        list.devices = []
        actions.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .milliseconds(30))
        actions.restart(device: Self.booted(at: .distantPast))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        try await Task.sleep(for: .milliseconds(200))
        guard case .notConfirmed = actions.returnWaits.last?.state else {
            Issue.record("The orange result didn't stay: \(actions.returnWaits)")
            return
        }
    }

    @Test("While VoiceOver runs a green result stays until dismissed; once it stops, the result closes")
    func greenStaysWithVoiceOver() async throws {
        let list = List()
        let actions = controller(TrapHardware(), list, log: ActivityLog())
        actions.backResultLifetime = .milliseconds(20)
        let voiceOver = Flag(true)
        actions.isVoiceOverRunning = { voiceOver.value }
        list.devices = [Self.dfu(id: 33, ecid: Self.ecid, at: .now.addingTimeInterval(5))]

        actions.enterDFU(device: Self.booted(at: .distantPast))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        let result = try #require(actions.returnWaits.last)
        #expect(result.state == .back)
        try await Task.sleep(for: .milliseconds(200))
        #expect(actions.returnWaits.contains { $0.id == result.id })

        voiceOver.value = false
        await actions.closingTask?.value
        #expect(!actions.returnWaits.contains { $0.id == result.id })
    }

    /// A value a test changes while the controller reads it.
    private final class Flag {
        var value: Bool
        init(_ value: Bool) { self.value = value }
    }

    @Test("A new action on a device replaces its earlier result; another device's result stays")
    func newActionReplacesResult() async throws {
        let list = List()
        let actions = controller(TrapHardware(), list, log: ActivityLog())
        actions.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .milliseconds(30))
        let first = Self.booted(id: 0x1000_0A01, at: .distantPast)
        let other = Self.booted(id: 0x1000_0B02, ecid: Self.otherECID, at: .distantPast)
        actions.restart(device: first)
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        actions.restart(device: other)
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.count == 2)
        // The first device again: its old (orange) result goes, the other's stays.
        actions.restart(device: first)
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.count == 2)
        #expect(actions.returnWaits.first?.target == DeviceActionController.Target(other))
    }

    @Test("A missed reply is watched for a short time instead of failing at once")
    func missedReply() async throws {
        let hardware = TrapHardware()
        hardware.vdmOutcome = .replyMissed
        let list = List()
        let log = ActivityLog()
        let actions = controller(hardware, list, log: log)
        list.devices = [Self.recovery(id: 12, ecid: Self.ecid, at: .now.addingTimeInterval(5))]
        actions.restart(device: Self.recovery(id: 1, ecid: Self.ecid, at: .distantPast))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.last?.state == .back)
        #expect(log.entries.contains { $0.detail.hasPrefix("Restarted") && !$0.isFailure })

        // Without a watch, a missed reply is reported as such.
        actions.returnWatch = nil
        actions.restart(device: Self.recovery(id: 1, ecid: Self.ecid, at: .distantPast))
        await actions.currentTask?.value
        #expect(actions.lastError?.hasPrefix(VDMToolReplyMissed) == true)
    }

    @Test("A refused port asks for no password and sends nothing")
    func refusedPort() {
        let hardware = TrapHardware()
        hardware.portCheck = .failure(.throughHub)
        let actions = DeviceActionController(hardware: hardware)
        actions.restart(device: Self.booted())
        actions.enterDFU(device: Self.booted())
        #expect(actions.runningAction == nil)
        #expect(actions.lastError == USBCPort.Refusal.throughHub.message)
        #expect(!hardware.calls.contains { $0.hasPrefix("VDM") })
        #expect(actions.portRefusal(for: Self.booted()) == .throughHub)
    }

    @Test("The helper is told which device: its registry entry ID")
    func entryIDPassed() async {
        let hardware = TrapHardware()
        let actions = DeviceActionController(hardware: hardware)
        actions.restart(device: Self.booted(id: 0x1000_0ABC))
        await actions.currentTask?.value
        #expect(hardware.calls.contains("VDM reboot 10000abc"))
    }

    @Test("A Restore succeeds once the device has started up; a Mac once it is back in Running mode")
    func restoreWaits() async throws {
        let list = List()
        let restore = RestoreController(run: { _, _ in AsyncThrowingStream { $0.finish() } })
        restore.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5))
        list.devices = [Self.booted(id: 13, at: .now.addingTimeInterval(5))]
        let job = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.ecid), deviceName: "iPhone"))
        await job.value
        #expect(restore.job?.state == .succeeded)
        #expect(restore.job?.note == nil)

        // A Mac: back once the same ECID is in Running mode (Setup Assistant, checked 2026-12-14).
        list.devices = [Self.restoringMac(id: 16, ecid: Self.otherECID), Self.running(id: 17, ecid: Self.otherECID, at: .now.addingTimeInterval(5))]
        let mac = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.otherECID),
                                             deviceName: "Mac", isMac: true))
        await mac.value
        #expect(restore.job?.state == .succeeded)
        #expect(restore.job?.note == nil)
    }

    @Test("A restored Mac seen only in the restore stage, or not at all, is not confirmed, never back or failed")
    func restoredMacNotSeen() async throws {
        let list = List()
        let log = ActivityLog()
        let restore = RestoreController(activityLog: log, run: { _, _ in AsyncThrowingStream { $0.finish() } })
        restore.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .milliseconds(50))
        // The same ECID in the restore OS (0x12AC, Restoring): not back.
        list.devices = [Self.restoringMac(id: 18, at: .now.addingTimeInterval(5))]
        let job = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.ecid),
                                             deviceName: "Mac", isMac: true))
        await job.value
        #expect(restore.job?.state == .succeeded)
        let message = DeviceReturnExpectation.restore(ecid: Self.ecid, isMac: true).notBackMessage
        #expect(restore.job?.note == message)
        #expect(message.contains(DeviceReturnExpectation.macMayBeHidden))
        #expect(!message.contains("doesn’t appear on USB"))
        #expect(log.entries.last?.isWarning == true && log.entries.last?.isFailure == false)
    }

    @Test("After Restart a Mac is back once the same ECID is in Running mode; another Mac or the restore stage isn't")
    func restartedMacBackInRunning() async throws {
        let list = List()
        let start = Date.now
        let unknownDFU = Self.dfu(id: 1, ecid: Self.ecid, at: .distantPast)
        let expectation = DeviceReturnExpectation.restart(of: unknownDFU, timeout: .milliseconds(150))

        list.devices = [Self.running(id: 40, ecid: Self.otherECID), Self.restoringMac(id: 41)]
        #expect(await watch(list).wait(for: expectation, since: start) == .notBack(expectation.notBackMessage))
        list.devices.append(Self.running(id: 42))
        #expect(await watch(list).wait(for: expectation, since: start) == .back)

        // A known Mac through the action: green once it's back in Running mode.
        let hardware = TrapHardware()
        let log = ActivityLog()
        let actions = controller(hardware, list, log: log)
        list.devices = [Self.running(id: 43, at: .now.addingTimeInterval(5))]
        actions.restart(device: Self.knownMacInRecovery(id: 0x1000_0E05))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.last?.state == .back)

        // Not seen: orange, with the accurate word about Macs, never failed.
        list.devices = []
        actions.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .milliseconds(50))
        actions.restart(device: Self.knownMacInRecovery(id: 0x1000_0E06))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        guard case .notConfirmed(let text) = actions.returnWaits.last?.state else {
            Issue.record("Expected not confirmed: \(String(describing: actions.returnWaits.last?.state))")
            return
        }
        #expect(text.hasSuffix(DeviceReturnExpectation.macMayBeHidden))
        #expect(!log.entries.contains { $0.isFailure })
    }

    @Test("A Restore of a device that may be a Mac (no known model, in Recovery) that doesn't show up isn't a failure")
    func restoreOfPossibleMac() async throws {
        let list = List()
        let log = ActivityLog()
        let restore = RestoreController(activityLog: log, run: { _, _ in AsyncThrowingStream { $0.finish() } })
        restore.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .milliseconds(50))
        let unknown = Self.recovery(id: 14, ecid: Self.ecid)
        #expect(DeviceReturnExpectation.mayBeMac(unknown))
        #expect(!DeviceReturnExpectation.mayBeMac(Self.booted()))

        let job = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.ecid),
                                             deviceName: "Unknown", mayBeMac: true))
        await job.value
        #expect(restore.job?.state == .succeeded)
        #expect(restore.job?.note == DeviceReturnExpectation.restore(ecid: Self.ecid, mayBeMac: true).notBackMessage)
        #expect(log.entries.last?.isFailure == false)
        #expect(log.entries.last?.isWarning == true)

        // Back on USB with the same ECID, but still in Recovery mode: the restore didn't work.
        list.devices = [Self.recovery(id: 15, ecid: Self.ecid)]
        let stuck = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.ecid),
                                               deviceName: "Unknown", mayBeMac: true, masked: ["Placeholder’s Mac"]))
        await stuck.value
        #expect(restore.job?.state == .failed(RestoreController.stillInDeviceMode(.recovery)))
        #expect(log.entries.last?.isFailure == true)
        #expect(log.entries.last?.identifiers.contains { $0.value == "Placeholder’s Mac" } == true)
        list.devices = []

        // A known iPhone that doesn't come back still fails.
        let iPhone = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.otherECID),
                                                deviceName: "iPhone"))
        await iPhone.value
        if case .failed = restore.job?.state {} else { Issue.record("expected a failure, got \(String(describing: restore.job?.state))") }
    }

    // MARK: A running Mac

    @Test("After a running Mac's Restart: back once a Running Mac with the same ECID appears; a Mac word, never “unlock”")
    func runningMacRestart() async {
        let list = List()
        let start = Date.now
        let before = Self.running(id: 50, at: .distantPast, modelInfo: nil)
        let expectation = DeviceReturnExpectation.restart(of: before, timeout: .milliseconds(150))
        #expect(expectation.modes == [.running])
        #expect(expectation.mayStayHidden)
        #expect(!expectation.notBackMessage.contains("unlock"))
        #expect(expectation.notBackMessage.hasSuffix(DeviceReturnExpectation.macMayBeHidden))

        // The old row, another Mac, and the same Mac mid-restore: not back.
        list.devices = [before, Self.running(id: 51, ecid: Self.otherECID), Self.restoringMac(id: 52)]
        #expect(await watch(list).wait(for: expectation, since: start) == .notBack(expectation.notBackMessage))
        list.devices.append(Self.running(id: 53))
        #expect(await watch(list).wait(for: expectation, since: start) == .back)
    }

    @Test("After a running Mac's Enter DFU: green only with the same ECID; Debug USB without one is orange, naming the port")
    func runningMacEnterDFU() async {
        let list = List()
        let start = Date.now
        let before = Self.running(id: 60, at: .distantPast)
        let expectation = DeviceReturnExpectation.dfu(of: before, timeout: .milliseconds(300))
        #expect(expectation.modes == [.dfu])
        #expect(expectation.locationID == Self.macLocation)
        #expect(!expectation.mayStayHidden)

        // Debug USB at the Mac's own USB location, no ECID: not confirmed, never back.
        list.devices = [Self.debugUSB(id: 61, location: Self.macLocation)]
        #expect(await watch(list).wait(for: expectation, since: start) == .backUnconfirmed(DeviceReturnResult.samePortNote))
        // At another location: not confirmed either, and it says so.
        list.devices = [Self.debugUSB(id: 62, location: 0x0020_0000)]
        #expect(await watch(list).wait(for: expectation, since: start) == .backUnconfirmed(DeviceReturnResult.otherPortNote))
        // Identified by Apple Configurator with the same ECID: back.
        var identified = Self.debugUSB(id: 63, location: Self.macLocation)
        identified.configurator = ConfiguratorDevice(ecid: Configurator.cfgutilECID(Self.ecid), udid: nil,
                                                     deviceType: "Mac15,12", locationID: nil)
        list.devices = [identified]
        #expect(await watch(list).wait(for: expectation, since: start) == .back)
        // With another ECID: not this Mac.
        identified.configurator = ConfiguratorDevice(ecid: Configurator.cfgutilECID(Self.otherECID), udid: nil,
                                                     deviceType: "Mac15,12", locationID: nil)
        list.devices = [identified]
        #expect(await watch(list).wait(for: expectation, since: start) == .notBack(expectation.notBackMessage))

        // The location note is only for a running Mac.
        #expect(DeviceReturnExpectation.dfu(of: Self.booted()).locationID == nil)
    }

    @Test("Through the action: a running Mac's Enter DFU ending in Debug USB without an ECID is orange, never green")
    func runningMacEnterDFUAction() async throws {
        let hardware = TrapHardware()
        let list = List()
        let log = ActivityLog()
        let actions = controller(hardware, list, log: log)
        list.devices = [Self.debugUSB(id: 64, location: Self.macLocation, at: .now.addingTimeInterval(5))]
        actions.enterDFU(device: Self.running(id: 0x1000_0F01, at: .distantPast))
        await actions.currentTask?.value
        await actions.currentWaitTask?.value
        #expect(actions.returnWaits.last?.state == .notConfirmed(DeviceReturnResult.samePortNote))
        #expect(log.entries.last?.isWarning == true && log.entries.last?.isFailure == false)
    }

    @Test("The bar's words: after Enter DFU the device “is in DFU mode” (it wasn't before); after Restart it “is back”")
    func arrivalWords() {
        let mac = Self.running(id: 0x51)
        let dfu = DeviceReturnExpectation.dfu(of: mac)
        #expect(dfu.arrivedText == "is in DFU mode")
        #expect(dfu.awaitedText == "to appear in DFU mode")
        #expect(dfu.missedText == "didn’t appear in DFU mode")
        #expect(!dfu.notBackMessage.contains("come back"))
        let restart = DeviceReturnExpectation.restart(of: mac)
        #expect(restart.arrivedText == "is back")
        #expect(restart.awaitedText == "to come back")
        #expect(restart.missedText == "didn’t come back")
        // A missed reply keeps the Mac's USB location for the orange note.
        #expect(dfu.afterMissedReply().locationID == Self.macLocation)
        let recovery = DeviceReturnExpectation.restart(of: Self.knownMacInRecovery(id: 0x52))
        #expect(recovery.arrivedText.hasPrefix("is back"))
    }
}
