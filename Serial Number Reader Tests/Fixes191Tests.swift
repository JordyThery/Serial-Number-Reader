import Foundation
import JTKit
import Testing
@testable import Serial_Number_Reader

extension RestoreController {
    /// For tests about something else than the device's mode: every ECID
    /// counts as a device connected in Recovery mode. Tests of that check
    /// pass their own `deviceMode`.
    convenience init(activityLog: ActivityLog? = nil, demo: DemoUSB? = nil,
                     run: @escaping @Sendable (Configurator.Operation, String) -> AsyncThrowingStream<ConfiguratorEvent, any Error>
                        = { LiveUSBHardware().runConfigurator($0, ecid: $1) }) {
        self.init(activityLog: activityLog, demo: demo, deviceMode: { _ in .recovery }, run: run)
    }
}

/// Restore and Revive only for a device still connected in Recovery or DFU
/// mode, in the sheets and in the controller; Apple's own cfgutil only; the
/// root side runs only a checked copy of the app.
@MainActor
struct Fixes191Tests {
    private nonisolated static let ecid = "001A2B3C4D5E6F71"

    private static func device(_ mode: DeviceMode, id: UInt64 = 0x1000_0B01, connected: Bool = true) -> USBDevice {
        var device = USBDevice(id: id, mode: mode, productID: mode == .normal ? 0x12A8 : 0x1281,
                               usbProductName: "iPhone", descriptor: nil,
                               udid: "00008140-\(ecid)", modelInfo: nil, connectedAt: .now)
        device.isConnected = connected
        return device
    }

    // MARK: Restore and Revive: Recovery or DFU only

    @Test("Only Recovery and DFU accept a Restore or Revive")
    func modesThatAcceptRestore() {
        #expect(DeviceMode.recovery.acceptsRestore && DeviceMode.dfu.acceptsRestore)
        for mode in [DeviceMode.normal, .running, .restoring] {
            #expect(!mode.acceptsRestore)
            #expect(!DeviceActionAvailability.Offers(device: Self.device(mode)).restore)
        }
        #expect(DeviceActionAvailability.Offers(device: Self.device(.recovery)).restore)
        #expect(DeviceActionAvailability.Offers(device: Self.device(.dfu)).restore)
    }

    @Test("The sheets refuse a row that was unplugged or left Recovery or DFU mode")
    func sheetRefusal() {
        #expect(Self.device(.recovery).restoreModeRefusal == nil)
        #expect(Self.device(.dfu).restoreModeRefusal == nil)
        #expect(Self.device(.recovery, connected: false).restoreModeRefusal == RestoreController.deviceGone)
        #expect(Self.device(.normal).restoreModeRefusal == RestoreController.notInRecoveryOrDFU)
        #expect(Self.device(.running).restoreModeRefusal == RestoreController.notInRecoveryOrDFU)
        #expect(Self.device(.restoring).restoreModeRefusal == RestoreController.notInRecoveryOrDFU)
    }

    @Test("The device list's answer: disconnected rows don't count, a doubtful case is refused")
    func connectedMode() {
        let ecid = Configurator.cfgutilECID(Self.ecid)
        #expect(RestoreController.connectedMode(ofECID: ecid, among: []) == nil)
        // The old Recovery row, now disconnected, and the device booted.
        let left = [Self.device(.recovery, id: 1, connected: false), Self.device(.normal, id: 2)]
        #expect(RestoreController.connectedMode(ofECID: ecid, among: left) == .normal)
        #expect(RestoreController.connectedMode(ofECID: ecid, among: [Self.device(.dfu, id: 3)]) == .dfu)
        let both = [Self.device(.recovery, id: 4), Self.device(.normal, id: 5)]
        #expect(RestoreController.connectedMode(ofECID: ecid, among: both) == .normal)
        #expect(RestoreController.connectedMode(ofECID: "0x99", among: [Self.device(.recovery)]) == nil)
    }

    @Test("The controller checks the device right before it starts, whatever the sheet showed",
          arguments: [DeviceMode?.none, .normal, .running, .restoring])
    func controllerRefuses(mode: DeviceMode?) {
        let started = Counter()
        let restore = RestoreController(deviceMode: { _ in mode }, run: { _, _ in
            started.add()
            return AsyncThrowingStream { $0.finish() }
        })
        let ecid = Configurator.cfgutilECID(Self.ecid)
        #expect(restore.start(.restore(ipsw: nil), ecid: ecid, deviceName: "iPhone") == nil)
        #expect(restore.refusal == (mode == nil ? RestoreController.deviceGone : RestoreController.notInRecoveryOrDFU))
        #expect(restore.start(.revive, ecid: ecid, deviceName: "iPhone") == nil)
        #expect(restore.job == nil)
        #expect(started.value == 0)
    }

    @Test("The controller starts for a device in Recovery or DFU mode", arguments: [DeviceMode.recovery, .dfu])
    func controllerStarts(mode: DeviceMode) async throws {
        var asked: [String] = []
        let restore = RestoreController(deviceMode: { asked.append($0); return mode },
                                        run: { _, _ in AsyncThrowingStream { $0.finish() } })
        let ecid = Configurator.cfgutilECID(Self.ecid)
        let job = try #require(restore.start(.revive, ecid: ecid, deviceName: "iPhone"))
        await job.value
        #expect(asked == [ecid])
        #expect(restore.job?.state == .succeeded)
    }

    @Test("The app's controller asks the device list, the pretend iPhone's in Demo Mode included")
    func appWiring() throws {
        let mode = DemoMode(key: "demoMode", arguments: ["app", DemoMode.launchArgument, "YES"])
        let usb = DemoUSB(mode: mode, rebootTime: .zero, stepTime: .zero)
        usb.connect()
        let restore = RestoreController(demo: usb,
                                        deviceMode: { RestoreController.connectedMode(ofECID: $0, among: usb.devices) },
                                        run: { _, _ in AsyncThrowingStream { $0.finish() } })
        let booted = try #require(usb.devices.first { $0.isConnected })
        #expect(booted.mode == .normal)
        // Booted: refused, as a real device would be.
        #expect(restore.start(.revive, ecid: try #require(booted.configuratorECID), deviceName: "iPhone") == nil)
        #expect(restore.refusal == RestoreController.notInRecoveryOrDFU)
    }

    // MARK: cfgutil: Apple's only

    @Test("A file that isn't Apple's cfgutil is never accepted")
    func cfgutilSignature() throws {
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(Configurator.cfgutilRequirement as CFString, [], &requirement) == errSecSuccess)
        // The app itself: validly signed, but not Apple's cfgutil.
        let own = try #require(Bundle.main.executableURL)
        #expect(!Configurator.isSignedByApple(own))
        // An Apple system binary with another identifier.
        #expect(!Configurator.isSignedByApple(URL(fileURLWithPath: "/bin/ls")))
        #expect(!Configurator.isSignedByApple(URL(fileURLWithPath: "/nonexistent/cfgutil")))
    }

    @Test("Apple Configurator's own cfgutil is accepted (only checks the signature; nothing runs)",
          .enabled(if: FileManager.default.fileExists(atPath: "/Applications/Apple Configurator.app/Contents/MacOS/cfgutil")))
    func appleCfgutilAccepted() {
        #expect(Configurator.isSignedByApple(URL(fileURLWithPath: "/Applications/Apple Configurator.app/Contents/MacOS/cfgutil")))
    }

    @Test("A copy of cfgutil changed after signing is refused")
    func changedCfgutilRefused() throws {
        let source = URL(fileURLWithPath: "/Applications/Apple Configurator.app/Contents/MacOS/cfgutil")
        try #require(FileManager.default.fileExists(atPath: source.path), "Apple Configurator isn’t installed here")
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfgutil-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appending(path: "cfgutil")
        var data = try Data(contentsOf: source)
        // A byte inside the first architecture's code (a universal file's
        // padding between architectures isn't signed code).
        let isFat = data.prefix(4) == Data([0xCA, 0xFE, 0xBA, 0xBE])
        let sliceStart = isFat ? data[16..<20].reduce(0) { $0 << 8 | Int($1) } : 0
        data[sliceStart + 0x2000] ^= 0xFF
        try data.write(to: copy)
        #expect(!Configurator.isSignedByApple(copy))
    }

    // MARK: The root side runs only a checked copy

    private static func runShell(_ command: String) throws -> ProcessOutput {
        try ProcessOutput.run(URL(fileURLWithPath: "/bin/sh"), ["-c", command])
    }

    private static func leftovers() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/private/var/tmp")) ?? []
        return Set(names.filter { $0.hasPrefix("SerialNumberReader.") })
    }

    @Test("The root command copies the app, checks the copy and runs only the copy (run here as the user, with an argument the app refuses at once)")
    func rootCommandRunsCheckedCopy() throws {
        let requirement = try #require(DeviceActionController.ownRequirementText())
        let executable = try #require(Bundle.main.executableURL)
        let before = Self.leftovers()
        // `--vdm` alone: the copy exits at once with "Unknown arguments.",
        // before anything else; nothing reaches USB.
        let command = DeviceActionController.rootShellCommand(bundle: Bundle.main.bundlePath,
                                                              executableName: executable.lastPathComponent,
                                                              requirement: requirement, arguments: ["--vdm"])
        let result = try Self.runShell(command)
        #expect(result.status == 1)
        #expect(result.errorText.contains("Unknown arguments."))
        #expect(!result.errorText.contains(DeviceActionController.copyUnverified))
        #expect(Self.leftovers() == before)
    }

    @Test("A copy that doesn't meet the app's requirement never runs")
    func rootCommandRefusesOtherCode() throws {
        let executable = try #require(Bundle.main.executableURL)
        let before = Self.leftovers()
        let command = DeviceActionController.rootShellCommand(bundle: Bundle.main.bundlePath,
                                                              executableName: executable.lastPathComponent,
                                                              requirement: #"identifier "com.example.other""#,
                                                              arguments: ["--vdm"])
        let result = try Self.runShell(command)
        #expect(result.status == DeviceActionController.copyRefusedExitCode)
        #expect(result.errorText.contains(DeviceActionController.copyUnverified))
        #expect(!result.errorText.contains("Unknown arguments."))
        #expect(Self.leftovers() == before)
        // Shown as it is: the helper's last line.
        #expect(DeviceActionController.helperMessage(result.errorText) == DeviceActionController.copyUnverified)
    }

    @Test("The root command quotes everything that comes from outside")
    func rootCommandQuoting() {
        let command = DeviceActionController.rootShellCommand(bundle: "/Applications/It's $(here).app",
                                                              executableName: "Serial Number Reader",
                                                              requirement: #"identifier "x" and anchor apple"#,
                                                              arguments: ["--vdm", "reboot", "--entry", "1a"])
        #expect(command.contains(#"'/Applications/It'\''s $(here).app'"#))
        #expect(command.contains(#"-R '=identifier "x" and anchor apple'"#))
        #expect(command.contains(#""$d/App.app/Contents/MacOS/"'Serial Number Reader' '--vdm' 'reboot' '--entry' '1a'"#))
        #expect(command.hasPrefix("d=$(/usr/bin/mktemp -d /private/var/tmp/SerialNumberReader.XXXXXX)"))
    }

    // MARK: Smaller fixes

    @Test("Only a model identifier and a build number are sent to ipsw.me")
    func ipswLookupValues() async {
        #expect(FirmwareSigning.isModelIdentifier("iPhone17,3"))
        #expect(FirmwareSigning.isModelIdentifier("Mac15,12"))
        for odd in ["iPhone17,3/../x", "iPhone17,3?type=x", "iPhone", "", "iPhone 17,3"] {
            #expect(!FirmwareSigning.isModelIdentifier(odd))
        }
        #expect(FirmwareSigning.isBuildNumber("25A0042"))
        #expect(FirmwareSigning.isBuildNumber("22G100a"))
        for odd in ["25A/0042", "25A0042?x", "abc", "25A0042XYZ12"] {
            #expect(!FirmwareSigning.isBuildNumber(odd))
        }
        // Refused before any request: not checked, nothing asked.
        #expect(await FirmwareSigning.isSigned(productType: "iPhone17,3?x=1", build: "25A0042") == .notChecked)
        #expect(await FirmwareSigning.isSigned(productType: "iPhone17,3", build: "../x") == .notChecked)
        #expect(await FirmwareSigning.latestSigned(productType: "iPhone17,3/x") == nil)
    }

    @Test("Demo Mode's latest version is the one the pretend iPhone runs")
    func demoLatestMatchesPretendIPhone() throws {
        let sample = try #require(PretendIPhone.sample)
        #expect(FirmwareSigning.demoLatest.version == sample.osVersion)
        #expect(FirmwareSigning.demoLatest.build == PretendIPhone.build)
    }

    @Test("A port controller that can't be read gets the port's own wording, not “no connection”")
    func helperPortFailureWording() {
        for line in ["IOCreatePlugInInterfaceForService failed.", "QueryInterface failed.", "Reading the USB-C port failed."] {
            #expect(USBErrorText.plain(DeviceActionController.helperMessage("0:214: execution error: \(line) (3)"))
                    == USBErrorText.portNoResponse)
        }
    }
}

/// Counts calls from any thread.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
