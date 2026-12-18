import Foundation
import JTKit
import JTKitTestSupport
import SwiftUI
import Testing
@testable import Serial_Number_Reader

/// A running Apple silicon Mac on a USB-C cable (Running mode) and a Mac in
/// the restore OS (Restoring mode): how they are recognized, what is read,
/// the Jamf lookup as a computer, and that neither is offered or sent any USB
/// action. Made-up identifiers only.
@MainActor
@Suite("Running and restoring Macs")
struct RunningMacTests {
    private nonisolated static let serial = "PLACEHOLDM01"
    private nonisolated static let ecid: UInt64 = 0x001A_2B3C_4D5E_6F80
    private nonisolated static let restoreUDID = "00008122-001A2B3C4D5E6F80"

    /// A Mac as the IORegistry lists it, with made-up values.
    private func mac(productID: Int = 0x1905, name: String? = "Mac", serial: String? = serial,
                     version: Int? = 0x1512, id: UInt64 = 0x1000_5881) -> USBDevice? {
        USBDeviceMonitor.device(entryID: id, productID: productID, productName: name, serialString: serial,
                                registryECID: Self.ecid, deviceVersion: version, locationID: 0x0010_0000)
    }

    private func running() throws -> USBDevice { try #require(mac()) }
    private func restoring() throws -> USBDevice {
        try #require(mac(productID: 0x12AC, serial: Self.restoreUDID, id: 0x1000_5882))
    }

    // MARK: Recognition

    @Test("Apple vendor, 0x1901–0x1905 and the USB name “Mac”: Running, with the serial and ECID")
    func recognized() throws {
        let device = try running()
        #expect(device.mode == .running)
        #expect(device.serialNumber == Self.serial)
        #expect(device.ecid == "001A2B3C4D5E6F80")
        #expect(device.descriptor == nil && device.udid == nil)
        #expect(device.identityKey == Self.serial)
        #expect(device.serialStatusText == Self.serial)

        for productID in 0x1901...0x1905 {
            #expect(mac(productID: productID)?.mode == .running)
        }
    }

    @Test("Not a running Mac: another product ID, or another USB name")
    func notRecognized() {
        #expect(mac(productID: 0x1900) == nil)
        #expect(mac(productID: 0x1906) == nil)
        #expect(mac(name: "Thunderbolt Bridge") == nil)
        #expect(mac(name: nil) == nil)
        // A booted iPhone is still Normal; an iPhone in the restore OS is Restoring (see restoringIPhoneAndIPad).
        #expect(mac(productID: 0x12A8, name: "iPhone", serial: Self.restoreUDID)?.mode == .normal)
        #expect(mac(productID: 0x12AC, name: "iPhone", serial: Self.restoreUDID)?.mode == .restoring)
    }

    @Test("A serial string that is empty gives no serial number and no lookup")
    func noSerial() throws {
        let device = try #require(mac(serial: "  "))
        #expect(device.serialNumber == nil)
        #expect(device.jamfQuery == nil)
        #expect(device.serialStatusText == "Not reported over USB")
    }

    // MARK: Model from the USB device version

    @Test("The model from the device version, only when the model list has that exact identifier")
    func modelFromVersion() throws {
        // Both seen on hardware (2026-12-14).
        #expect(try running().modelInfo?.identifier == "Mac15,12")
        #expect(try running().modelDisplayName == "MacBook Air (13-inch, M3, 2024)")
        #expect(mac(version: 0x1703)?.modelInfo?.identifier == "Mac17,3")

        // Not in the list, not BCD, zero, or missing: no model, shown as “Mac”.
        for version in [0x9999, 0x151A, 0x1A12, 0x0000, 0x1500, 0x1_0000] {
            #expect(ModelDatabase.shared.mac(usbDeviceVersion: version) == nil, "0x\(String(version, radix: 16))")
        }
        let unknown = try #require(mac(version: 0x9999))
        #expect(unknown.modelInfo == nil)
        #expect(unknown.modelDisplayName == "Mac")
        #expect(mac(version: nil)?.modelInfo == nil)
    }

    // MARK: Lookups

    @Test("Looked up in Jamf by its serial number, as a computer")
    func jamfComputerLookup() async throws {
        let device = try running()
        #expect(device.jamfQuery == .serialNumber(Self.serial))
        #expect(device.computerLookup == .always)
        // Also without a known model.
        #expect(mac(version: 0x9999)?.computerLookup == .always)

        let server = MockServer { request in
            switch request.path {
            case "/api/oauth/token":
                return .json(200, #"{"access_token": "t", "expires_in": 1200}"#)
            case "/api/v2/mobile-devices/detail":
                return .json(200, #"{"totalCount": 0, "results": []}"#)
            default:
                return .json(200, #"{"totalCount": 1, "results": [{"id": "42", "general": {"name": "Lab Mac"}, "hardware": {"serialNumber": "\#(Self.serial)"}}]}"#)
            }
        }
        let config = try #require(JamfConfiguration.make(
            urlString: "pro.example.com", credentials: .clientCredentials(clientID: "c", clientSecret: "s")))
        let client = try JamfService(configuration: config, recorder: RequestRecorder(
            session: server.session, log: ActivityLog(), service: "Jamf Pro", connection: "Test"))

        let query = try #require(device.jamfQuery)
        let record = try #require(try await client.lookup(query, computers: device.computerLookup).record)
        #expect(record.kind == .computer)
        #expect(record.name == "Lab Mac")
        #expect(server.requests.contains { $0.path == "/api/v4/computers-inventory"
            && $0.queryValue("filter")?.contains(Self.serial) == true })
    }

    @Test("The session export lists a running Mac in Running mode with its serial")
    func export() throws {
        let row = SessionExport.row(for: try running(), jamf: .noMatch)
        #expect(row.mode == "Running")
        #expect(row.serialNumber == Self.serial)
        #expect(row.modelIdentifier == "Mac15,12")
    }

    // MARK: A Mac mid-restore

    @Test("The restore OS named “Mac” is Restoring: a Mac, no serial, no lookup, linked to the restore by its ECID")
    func restoringMac() throws {
        let device = try restoring()
        #expect(device.mode == .restoring)
        #expect(device.serialNumber == nil)
        #expect(device.jamfQuery == nil)
        #expect(device.computerLookup == .always)
        #expect(device.serialStatusText == USBDevice.notReadableWhileRestoring)
        #expect(device.modelInfo?.isMac == true)
        #expect(device.configuratorECID != nil)
        #expect(device.mode.color == .blue)
        #expect(device.kindName == "Mac")
        #expect(DeviceDetailView.noActionsText(for: device).hasPrefix("This Mac is being restored."))
    }

    @Test("An iPhone or iPad in the restore OS is Restoring too, whoever runs the restore: no actions, no lockdown read")
    func restoringIPhoneAndIPad() async throws {
        let trap = TrapHardware()
        let log = ActivityLog()
        let monitor = USBDeviceMonitor(hardware: trap)
        let actions = DeviceActionController(activityLog: log, hardware: trap)
        for (index, name) in ["iPhone", "iPad"].enumerated() {
            // The version number would read as a Mac model; only a device named "Mac" gets one.
            let device = try #require(mac(productID: 0x12AC, name: name, serial: Self.restoreUDID, version: 0x1512,
                                          id: 0x1000_5890 + UInt64(index)))
            #expect(device.mode == .restoring)
            #expect(device.modelInfo == nil && !device.isMacByUSBName)
            #expect(device.kindName == name)
            #expect(device.serialNumber == nil && device.jamfQuery == nil)
            #expect(device.computerLookup == .skip)
            #expect(device.udid == Self.restoreUDID && device.configuratorECID != nil)
            #expect(DeviceDetailView.noActionsText(for: device).hasPrefix("This \(name) is being restored."))

            let offers = DeviceActionAvailability.Offers(device: device)
            #expect(!offers.enterRecovery && !offers.bootToNormal && !offers.restart
                    && !offers.enterDFU && !offers.restore && !offers.removeTrust)
            let can = DeviceActionAvailability(device: device, busy: false, editingAssetTag: false, portRefusal: nil,
                                               configuratorAvailable: true, jamfState: .noMatch)
            #expect(!can.enterRecovery && !can.restart && !can.enterDFU && !can.restore && !can.removeTrust)

            monitor.add(device)
            monitor.refreshTrust(deviceID: device.id)
            actions.restart(device: device)
            actions.enterDFU(device: device)
            actions.enterRecovery(device: device)
            actions.bootToNormal(device: device)
            actions.removeTrust(device: device) {}
            #expect(actions.runningAction == nil)
            #expect(actions.lastError == DeviceActionController.noUSBActions)
        }
        await actions.currentTask?.value
        try await Task.sleep(for: .milliseconds(50))
        #expect(monitor.devices.count == 2 && monitor.devices.allSatisfy { $0.mode == .restoring })
        #expect(trap.calls.isEmpty, "no lockdown read, port check or action: \(trap.calls)")
        #expect(log.entries.isEmpty)
    }

    // MARK: No actions

    @Test("A running Mac is offered exactly Restart and Enter DFU, behind the port check; a restoring Mac nothing")
    func offers() throws {
        let mac = try running()
        let offers = DeviceActionAvailability.Offers(device: mac)
        #expect(offers.restart && offers.enterDFU)
        #expect(!offers.enterRecovery && !offers.bootToNormal && !offers.restore && !offers.removeTrust)
        // Port reachable: both possible, nothing else.
        let open = DeviceActionAvailability(device: mac, busy: false, editingAssetTag: false, portRefusal: nil,
                                            configuratorAvailable: true, jamfState: .noMatch)
        #expect(open.restart && open.enterDFU)
        #expect(!open.enterRecovery && !open.bootToNormal && !open.restore && !open.removeTrust)
        // The same port check as a Mac in Recovery: any refusal dims both.
        for refusal in [USBCPort.Refusal.intelMac, .rosetta, .throughHub, .portUnknown, .portNotActive, .deviceGone] {
            let closed = DeviceActionAvailability(device: mac, busy: false, editingAssetTag: false, portRefusal: refusal,
                                                  configuratorAvailable: true, jamfState: .noMatch)
            #expect(!closed.restart && !closed.enterDFU, "\(refusal)")
        }
        // Busy (another action, a restore, or the confirmation open): dimmed.
        let busy = DeviceActionAvailability(device: mac, busy: true, editingAssetTag: false, portRefusal: nil,
                                            configuratorAvailable: true, jamfState: .noMatch)
        #expect(!busy.restart && !busy.enterDFU)

        let restoring = try restoring()
        let none = DeviceActionAvailability.Offers(device: restoring)
        #expect(!none.enterRecovery && !none.bootToNormal && !none.restart
                && !none.enterDFU && !none.restore && !none.removeTrust)
        let can = DeviceActionAvailability(device: restoring, busy: false, editingAssetTag: false, portRefusal: nil,
                                           configuratorAvailable: true, jamfState: .noMatch)
        #expect(!can.restart && !can.enterDFU && !can.enterRecovery && !can.restore && !can.removeTrust)
        #expect(can.retryLookup)
    }

    @Test("Which action each mode allows, as the action controller checks it")
    func modeRefusals() {
        typealias Action = DeviceActionController.Action
        for mode in [DeviceMode.normal, .recovery, .dfu] {
            for action in [Action.reboot, .dfu] {
                #expect(DeviceActionController.modeRefusal(action, mode: mode) == nil)
            }
            // Exactly as the buttons offer them.
            #expect((DeviceActionController.modeRefusal(.enterRecovery, mode: mode) == nil) == (mode == .normal))
            #expect((DeviceActionController.modeRefusal(.removeTrust, mode: mode) == nil) == (mode == .normal))
            #expect((DeviceActionController.modeRefusal(.bootNormal, mode: mode) == nil) == (mode == .recovery))
        }
        #expect(DeviceActionController.modeRefusal(.reboot, mode: .running) == nil)
        #expect(DeviceActionController.modeRefusal(.dfu, mode: .running) == nil)
        for action in [Action.enterRecovery, .bootNormal, .removeTrust] {
            #expect(DeviceActionController.modeRefusal(action, mode: .running) == DeviceActionController.runningMacPowerOnly)
        }
        for action in [Action.reboot, .dfu, .enterRecovery, .bootNormal, .removeTrust] {
            #expect(DeviceActionController.modeRefusal(action, mode: .restoring) == DeviceActionController.noUSBActions)
        }
    }

    @Test("A running Mac: Restart and Enter DFU go to its own port; the other actions are refused before the hardware")
    func runningMacActions() async throws {
        let trap = TrapHardware()
        let log = ActivityLog()
        let monitor = USBDeviceMonitor(hardware: trap)
        let actions = DeviceActionController(activityLog: log, hardware: trap)
        let mac = try running()
        monitor.add(mac)
        monitor.refreshTrust(deviceID: mac.id)

        actions.enterRecovery(device: mac)
        #expect(actions.lastError == DeviceActionController.runningMacPowerOnly)
        actions.bootToNormal(device: mac)
        actions.removeTrust(device: mac) {}
        #expect(actions.lastError == DeviceActionController.runningMacPowerOnly)
        #expect(trap.calls.isEmpty, "no lockdown read, trust check or action: \(trap.calls)")

        // A refused port: no password, nothing sent.
        trap.portCheck = .failure(.throughHub)
        actions.restart(device: mac)
        actions.enterDFU(device: mac)
        #expect(actions.lastError == USBCPort.Refusal.throughHub.message)
        #expect(!trap.calls.contains { $0.hasPrefix("VDM") })

        // Its own port known: the helper gets the Mac's own registry entry.
        trap.portCheck = .success(.init(controllerID: 0x1000_0561, rid: 1, portNumber: 2))
        actions.restart(device: mac)
        await actions.currentTask?.value
        actions.enterDFU(device: mac)
        await actions.currentTask?.value
        let entry = String(mac.id, radix: 16)
        #expect(trap.calls.contains("VDM reboot \(entry)"))
        #expect(trap.calls.contains("VDM dfu \(entry)"))
        #expect(trap.calls.filter { $0.hasPrefix("VDM") }.count == 2)
        #expect(log.entries.filter { $0.detail.contains("over USB") }.count == 2)
    }

    @Test("A restoring Mac: every action is refused before anything reaches the hardware; no lockdown read on arrival")
    func restoringActionsRefused() async throws {
        let trap = TrapHardware()
        let log = ActivityLog()
        let monitor = USBDeviceMonitor(hardware: trap)
        let actions = DeviceActionController(activityLog: log, hardware: trap)
        let device = try restoring()
        monitor.add(device)
        monitor.refreshTrust(deviceID: device.id)
        actions.restart(device: device)
        actions.enterDFU(device: device)
        actions.enterRecovery(device: device)
        actions.bootToNormal(device: device)
        actions.removeTrust(device: device) {}
        #expect(actions.runningAction == nil)
        #expect(actions.lastError == DeviceActionController.noUSBActions)
        await actions.currentTask?.value
        #expect(trap.calls.isEmpty, "\(trap.calls)")
        #expect(log.entries.isEmpty)
    }

    @Test("The confirmation names the Mac by model and serial number and says it restarts at once, losing unsaved work")
    func confirmationText() throws {
        let mac = try running()
        for action in [RunningMacPowerAction.restart, .enterDFU] {
            let title = action.title(for: mac)
            let message = action.message(for: mac)
            #expect(title.contains("MacBook Air (13-inch, M3, 2024)"))
            #expect(message.contains("Serial number \(Self.serial)."))
            #expect(message.contains("at once"))
            #expect(message.contains("without shutting down"))
            #expect(message.contains("unsaved work is lost"))
            #expect(message.contains("administrator password"))
        }
        #expect(RunningMacPowerAction.restart.title(for: mac) == "Restart MacBook Air (13-inch, M3, 2024)?")
        #expect(RunningMacPowerAction.enterDFU.title(for: mac) == "Put MacBook Air (13-inch, M3, 2024) into DFU mode?")
        #expect(RunningMacPowerAction.restart.buttonTitle == "Restart")
        #expect(RunningMacPowerAction.enterDFU.buttonTitle == "Enter DFU")
        // No serial or model known: still says which Mac it can.
        let unknown = try #require(self.mac(serial: nil, version: 0x9999))
        #expect(RunningMacPowerAction.restart.title(for: unknown) == "Restart Mac?")
        #expect(RunningMacPowerAction.restart.message(for: unknown).hasPrefix("Serial number unknown."))
    }

    @Test("The words for a running or restoring Mac never mention an iPhone, iOS or trust")
    func noIPhoneWording() throws {
        for device in [try running(), try restoring()] {
            let mode = device.mode
            let text = DeviceDetailView.noActionsText(for: device)
            #expect(!text.isEmpty)
            for word in ["iPhone", "iPad", "iOS", "Trust"] {
                #expect(!text.contains(word), "\(mode): \(word)")
            }
        }
        let info = DeviceDetailView.noActionsText(for: try running())
        #expect(info == "Restart and Enter DFU need the Mac’s own USB-C port, connected directly to this Mac, and an administrator password. The Mac restarts at once, without shutting down.")
    }

    // MARK: Demo mode

    @Test("Demo mode is untouched: a real running Mac isn't listed, read or sent anything")
    func demoModeUntouched() throws {
        let trap = TrapHardware()
        let mode = DemoMode(key: "demoMode", arguments: ["app", DemoMode.launchArgument, "YES"])
        let usb = DemoUSB(mode: mode, rebootTime: .zero, stepTime: .zero)
        let monitor = USBDeviceMonitor(hardware: trap, demo: usb)
        let actions = DeviceActionController(activityLog: ActivityLog(), hardware: trap, demo: usb)
        monitor.start()
        defer { monitor.stop() }

        let device = try running()
        monitor.add(device)
        #expect(monitor.devices.allSatisfy(PretendIPhone.isPretend))
        #expect(!monitor.devices.contains { $0.mode == .running })
        actions.restart(device: device)
        #expect(actions.runningAction == nil)
        #expect(trap.calls.allSatisfy { $0 == "Configurator lookup" }, "\(trap.calls)")
        // The pretend iPhone is still a booted iPhone with its actions.
        let pretend = try #require(monitor.devices.first)
        #expect(pretend.mode == .normal && DeviceActionAvailability.Offers(device: pretend).restart)
    }

    // MARK: One Mac changing mode (matched by ECID)

    /// The Mac in DFU mode as it appears: Debug USB, no identifiers, at the
    /// running Mac's USB location.
    private func debugUSB(id: UInt64 = 0x1000_5890) throws -> USBDevice {
        try #require(USBDeviceMonitor.device(entryID: id, productID: 0x1881, productName: "Debug USB", serialString: nil,
                                             registryECID: nil, deviceVersion: nil, locationID: 0x0010_0000))
    }

    /// What Apple Configurator lists for that DFU device (made-up values).
    private func configuratorDFU(ecid: String = "0x1A2B3C4D5E6F80") -> ConfiguratorDevice {
        ConfiguratorDevice(ecid: ecid, udid: nil, deviceType: "Mac15,12", locationID: 0x0010_0000)
    }

    /// Waits up to five seconds for `condition` (Configurator is asked in the background).
    private func eventually(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test("Enter DFU: a DFU device Apple Configurator gives the running Mac's ECID is that Mac: its serial carries over, one row stays")
    func runningToDFUMerges() async throws {
        let trap = TrapHardware()
        trap.configuratorDevices = [configuratorDFU()]
        let monitor = USBDeviceMonitor(hardware: trap)
        let mac = try running()
        monitor.add(mac)
        monitor.markDisconnected(entryID: mac.id)
        let dfu = try debugUSB()
        monitor.add(dfu)
        await eventually { monitor.devices.count == 1 }

        #expect(monitor.devices.map(\.id) == [dfu.id], "the running row is removed, not kept as Disconnected")
        let merged = try #require(monitor.devices.first)
        #expect(merged.mode == .dfu)
        #expect(merged.serialNumber == Self.serial)
        #expect(merged.serialFromEarlierMode == Self.serial)
        #expect(merged.identityKey == Self.serial)
        // Looked up by that serial (as a computer), never by a UDID Jamf doesn't keep for a Mac.
        #expect(merged.jamfQuery == .serialNumber(Self.serial))
        #expect(merged.computerLookup == .always)
        #expect(DeviceDetailView.carriedSerialNote(for: merged).contains("came from the Mac before it entered DFU mode"))
        // The selection follows the Mac to its new row.
        #expect(monitor.replacements[mac.id] == dfu.id)
        #expect(DeviceSelection.next(selected: mac.id, old: [dfu.id, mac.id], new: [dfu.id],
                                     replacements: monitor.replacements) == dfu.id)
        // IOKit publishing the same entry again keeps the carried serial.
        monitor.add(dfu)
        #expect(monitor.devices.first?.serialFromEarlierMode == Self.serial)
    }

    @Test("Restart from DFU: the running Mac with the DFU device's ECID replaces the DFU row")
    func dfuToRunningMerges() async throws {
        let trap = TrapHardware()
        let monitor = USBDeviceMonitor(hardware: trap)
        var dfu = try debugUSB()
        dfu.configurator = configuratorDFU()
        monitor.add(dfu)
        monitor.markDisconnected(entryID: dfu.id)
        let mac = try running()
        monitor.add(mac)

        #expect(monitor.devices.map(\.id) == [mac.id], "the DFU row is removed, not kept as Disconnected")
        #expect(monitor.devices.first?.mode == .running)
        #expect(monitor.devices.first?.serialNumber == Self.serial)
        #expect(monitor.replacements[dfu.id] == mac.id)
    }

    @Test("Without an ECID match nothing merges: no serial is carried over, both rows stay")
    func noECIDMatchKeepsBoth() async throws {
        // Configurator gives the DFU device another ECID.
        let trap = TrapHardware()
        trap.configuratorDevices = [configuratorDFU(ecid: "0x00F0E0D0C0B0A090")]
        let monitor = USBDeviceMonitor(hardware: trap)
        let mac = try running()
        monitor.add(mac)
        monitor.markDisconnected(entryID: mac.id)
        let dfu = try debugUSB()
        monitor.add(dfu)
        await eventually { monitor.devices.first?.configurator != nil }
        #expect(monitor.devices.first?.configurator != nil)
        #expect(monitor.devices.map(\.id) == [dfu.id, mac.id])
        #expect(monitor.devices.first?.serialFromEarlierMode == nil)
        #expect(monitor.devices.first?.serialNumber == nil)
        #expect(monitor.replacements.isEmpty)

        // Configurator doesn't identify it (no ECID at all): the same.
        let unidentified = USBDeviceMonitor(hardware: TrapHardware())
        unidentified.add(mac)
        unidentified.markDisconnected(entryID: mac.id)
        unidentified.add(dfu)
        #expect(unidentified.devices.map(\.id) == [dfu.id, mac.id])
        #expect(unidentified.devices.first?.serialNumber == nil)
    }
}
