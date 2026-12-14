import AppKit
import Foundation
import JTKit
import Testing
@testable import Serial_Number_Reader

/// Version 1.9.0: Jordy's decisions on the 1.8.0 HIG review (2026-12-14).
/// Placeholder identifiers only.
@MainActor
@Suite("1.9.0: HIG review decisions")
struct Fixes190Tests {
    private nonisolated static let ecid = "001A2B3C4D5E6F70"

    private static func booted(id: UInt64 = 0x1000_0A01) -> USBDevice {
        USBDevice(id: id, mode: .normal, productID: 0x12A8, usbProductName: "iPhone", descriptor: nil,
                  udid: "00008140-\(ecid)", modelInfo: nil, connectedAt: .distantPast)
    }

    // MARK: FLOW-007: plain wording for low-level USB failures

    @Test("Each low-level USB message is shown as a plain sentence with a next step",
          arguments: [
              ("IOServiceMatching failed (IOPED).", USBErrorText.portControllerMissing),
              ("IOServiceGetMatchingService failed (IOPED).", USBErrorText.portControllerMissing),
              ("IORegistryEntryGetName failed (IOPED).", USBErrorText.portControllerMissing),
              ("IOCreatePlugInInterfaceForService failed.", USBErrorText.portNoResponse),
              ("QueryInterface failed.", USBErrorText.portNoResponse),
              ("Reading the USB-C port failed.", USBErrorText.portNoResponse),
              ("Couldn’t write the command to the USB-C port.", USBErrorText.portNoResponse),
              ("Couldn’t unlock the USB-C port.", USBErrorText.portNoResponse),
              ("Couldn’t prepare the USB-C port.", USBErrorText.portNoResponse),
              ("Couldn’t send the command to the device.", USBErrorText.commandNotAccepted),
              ("The device rejected the command.", USBErrorText.commandNotAccepted),
              ("Something unexpected went wrong.", USBErrorText.helperUnexpected),
              ("The command failed (exit 3).", USBErrorText.helperNoMessage),
              ("Couldn’t open the USB device interface (0xe00002c5).", USBErrorText.usbDeviceNotOpened),
              ("Couldn’t open the USB device interface.", USBErrorText.usbDeviceNotOpened),
              ("Couldn’t open the USB device (0xe00002c5).", USBErrorText.usbDeviceNotOpened),
              ("The command “saveenv” failed (0xe00002ed).", USBErrorText.bootToNormalNotAccepted),
              ("Couldn’t reach usbmuxd: connect failed (2).", USBErrorText.usbmuxNotReached),
              ("The device sent an unexpected reply (Request: EnterRecovery).", USBErrorText.unexpectedReply),
              ("The device refused the request (InvalidService).", USBErrorText.requestRefused),
              ("The trusted connection failed: handshake failed.", USBErrorText.secureConnectionFailed),
          ])
    func plainWording(technical: String, shown: String) {
        #expect(USBErrorText.plain(technical) == shown)
        // No API names on screen, and always something to do.
        for word in ["IOService", "IOPED", "QueryInterface", "usbmuxd", "0x", "RID"] {
            #expect(!shown.contains(word))
        }
        #expect(shown.contains("try") || shown.contains("Restart this Mac"))
    }

    @Test("Messages that are already plain are shown as they are, the root helper's own sentences included")
    func plainStaysPlain() {
        for text in [VDMToolPortChanged, VDMToolPortNotConnected, VDMToolReplyMissed,
                     "Another app has the device open. Quit Apple Configurator or Finder and try again.",
                     "The device is no longer connected.",
                     DeviceActionController.unverifiedApp] {
            #expect(USBErrorText.plain(text) == text)
        }
    }

    @Test("The screen shows the plain sentence under the device; the activity log keeps the technical line")
    func screenPlainLogTechnical() async throws {
        let hardware = TrapHardware()
        hardware.vdmOutcome = .failed("IOServiceMatching failed (IOPED).")
        let log = ActivityLog()
        let actions = DeviceActionController(activityLog: log, hardware: hardware)
        let device = Self.booted()
        actions.restart(device: device)
        await actions.currentTask?.value
        #expect(actions.lastError == USBErrorText.portControllerMissing)
        #expect(actions.lastErrorTarget?.isSameDevice(as: DeviceActionController.Target(device)) == true)
        let entry = try #require(log.entries.last)
        #expect(entry.isFailure)
        #expect(entry.note?.contains("IOServiceMatching failed (IOPED).") == true)
    }

    // MARK: FLOW-009: the restore's last step

    private final class List { var devices: [USBDevice] = [] }

    @Test("The restore's last step says how long it waits; Stop Waiting ends it as not confirmed, never failed")
    func restoreStopWaiting() async throws {
        let list = List()
        let log = ActivityLog()
        let restore = RestoreController(activityLog: log, run: { _, _ in AsyncThrowingStream { $0.finish() } })
        // The watch ends by itself after 30 seconds should Stop Waiting not
        // arrive; the step still names the real 2 minutes.
        restore.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .seconds(30))
        let job = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.ecid),
                                             deviceName: "iPhone"))
        // However busy the Mac: up to 20 seconds to reach the last step.
        for _ in 0..<2_000 where !restore.isWaitingForDevice { try await Task.sleep(for: .milliseconds(10)) }
        #expect(restore.isWaitingForDevice)
        #expect(restore.job?.step == "Waiting up to 2 minutes for the device to start up")
        #expect(restore.isRunning)

        restore.stopWaiting()
        await job.value
        #expect(!restore.isWaitingForDevice)
        #expect(restore.job?.state == .succeeded)
        #expect(restore.job?.note == RestoreController.stoppedWaiting)
        let entry = try #require(log.entries.last)
        #expect(entry.isWarning && !entry.isFailure)
    }

    @Test("Stop Waiting while the device is still in Recovery mode says so; still not confirmed, never failed")
    func stopWaitingStillInRecovery() async throws {
        let list = List()
        list.devices = [USBDevice(id: 0x1000_0E01, mode: .recovery, productID: 0x1281,
                                  usbProductName: "Apple Mobile Device (Recovery Mode)",
                                  descriptor: DescriptorParser.parse("CPID:8140 BDID:08 ECID:\(Self.ecid) SRNM:[PLACEHOLDR07]"),
                                  udid: nil, modelInfo: nil, connectedAt: .now)]
        let restore = RestoreController(run: { _, _ in AsyncThrowingStream { $0.finish() } })
        restore.returnWatch = DeviceReturnWatch(devices: { list.devices }, interval: .milliseconds(5),
                                                maximumWait: .seconds(30))
        let job = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.ecid),
                                             deviceName: "iPhone"))
        for _ in 0..<2_000 where !restore.isWaitingForDevice { try await Task.sleep(for: .milliseconds(10)) }
        restore.stopWaiting()
        await job.value
        #expect(restore.job?.state == .succeeded)
        #expect(restore.job?.note == RestoreController.stoppedWaitingInDeviceMode(.recovery))
    }

    @Test("Stop Waiting does nothing while Apple Configurator still runs")
    func stopWaitingOnlyAtTheEnd() async throws {
        let (stream, continuation) = AsyncThrowingStream<ConfiguratorEvent, any Error>.makeStream()
        let restore = RestoreController(run: { _, _ in stream })
        restore.returnWatch = DeviceReturnWatch(devices: { [] }, interval: .milliseconds(5),
                                                maximumWait: .milliseconds(30))
        let job = try #require(restore.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.ecid),
                                             deviceName: "iPhone"))
        continuation.yield(.step("Restoring"))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!restore.isWaitingForDevice)
        restore.stopWaiting()
        continuation.finish()
        await job.value
        // The wait ran to its end: not seen in time, as before.
        if case .failed = restore.job?.state {} else {
            Issue.record("Expected the restore to fail when the device isn't seen: \(String(describing: restore.job?.state))")
        }
    }

    // MARK: FLOW-010: a notification when a restore ends in the background

    private final class Notifications {
        var asked = 0
        var posted: [(title: String, body: String)] = []
        var active = false

        func make() -> RestoreNotifications {
            RestoreNotifications(isAppActive: { self.active }, askPermission: { self.asked += 1 },
                                 post: { self.posted.append(($0, $1)) })
        }
    }

    @Test("A restore that ends while the app isn't in front notifies, as the banner says it; in front it doesn't")
    func notifiesInBackground() async throws {
        let recorder = Notifications()
        let restore = RestoreController(run: { _, _ in AsyncThrowingStream { $0.finish() } })
        restore.notifications = recorder.make()

        // In the background: done.
        let first = try #require(restore.start(.revive, ecid: Configurator.cfgutilECID(Self.ecid), deviceName: "iPhone"))
        #expect(recorder.asked == 1)
        await first.value
        #expect(recorder.posted.map(\.title) == ["Revived iPhone"])
        #expect(recorder.posted.first?.body == restore.job?.detailText)

        // In the background: failed, with the reason.
        restore.dismiss()
        let failing = RestoreController(run: { _, _ in
            AsyncThrowingStream { $0.finish(throwing: Configurator.Failure(message: "The device disconnected.")) }
        })
        failing.notifications = recorder.make()
        let second = try #require(failing.start(.restore(ipsw: nil), ecid: Configurator.cfgutilECID(Self.ecid),
                                                deviceName: "iPad"))
        await second.value
        #expect(recorder.posted.last?.title == "Restore of iPad failed")
        #expect(recorder.posted.last?.body == "The device disconnected.")

        // In front: the banner is enough.
        recorder.active = true
        failing.dismiss()
        let third = try #require(failing.start(.revive, ecid: Configurator.cfgutilECID(Self.ecid), deviceName: "iPad"))
        await third.value
        #expect(recorder.posted.count == 2)
    }

    @Test("The pretend iPhone's restore in Demo Mode asks for no permission and posts no notification")
    func demoNeverNotifies() async throws {
        let recorder = Notifications()
        let mode = DemoMode(key: "demoMode", arguments: ["app", DemoMode.launchArgument, "YES"])
        let usb = DemoUSB(mode: mode, rebootTime: .zero, stepTime: .zero)
        let restore = RestoreController(demo: usb) { _, _ in AsyncThrowingStream { $0.finish() } }
        restore.notifications = recorder.make()
        let job = try #require(restore.start(.revive, ecid: Configurator.cfgutilECID(PretendIPhone.ecid),
                                             deviceName: "iPhone"))
        await job.value
        // Ended (here the pretend iPhone isn't listed, so it fails): either way, nothing asked or posted.
        #expect(restore.job.map { $0.state != .running } == true)
        #expect(recorder.asked == 0)
        #expect(recorder.posted.isEmpty)
    }

    @Test("A refused restore asks nothing and notifies nothing; by default (tests, previews) nothing is asked")
    func refusedAsksNothing() async throws {
        let recorder = Notifications()
        let restore = RestoreController(run: { _, _ in AsyncThrowingStream { _ in } })
        restore.notifications = recorder.make()
        _ = restore.start(.revive, ecid: Configurator.cfgutilECID(Self.ecid), deviceName: "iPhone")
        // A second start while the first runs is refused.
        #expect(restore.start(.revive, ecid: Configurator.cfgutilECID(Self.ecid), deviceName: "iPhone") == nil)
        #expect(recorder.asked == 1)
        #expect(recorder.posted.isEmpty)
        #expect(RestoreController().notifications.isAppActive())
    }

    // MARK: FLOW-006: no default button in the running-Mac confirmation

    @Test("The running-Mac confirmation has no default button: Return does nothing, Esc cancels")
    func runningMacConfirmationHasNoDefault() throws {
        let alert = NoDefaultConfirmation.makeAlert(title: "Restart Mac?", message: "…", confirmTitle: "Restart")
        #expect(alert.buttons.map(\.title) == ["Restart", "Cancel"])
        #expect(!alert.buttons.contains { $0.keyEquivalent == "\r" })
        #expect(alert.buttons[0].keyEquivalent.isEmpty)
        #expect(alert.buttons[0].hasDestructiveAction)
        #expect(alert.buttons[1].keyEquivalent == "\u{1b}")
    }

    // MARK: NAV-003: the bars above the details

    @Test("The bars above the details take at most 40% of the column, and all of their height while it fits")
    func barsCapped() {
        #expect(TopBars.height(content: 0, column: 600) == 0)
        #expect(TopBars.height(content: 120, column: 600) == 120)
        #expect(TopBars.height(content: 400, column: 600) == 240)
        #expect(TopBars.height(content: 400, column: 441) == 176)
        // Before the column is measured: the bars as they are.
        #expect(TopBars.height(content: 90, column: 0) == 90)
        #expect(TopBars.isCapped(content: 400, column: 600))
        #expect(!TopBars.isCapped(content: 120, column: 600))
    }
}
