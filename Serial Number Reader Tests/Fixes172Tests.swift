import Foundation
import JTKit
import Testing
@testable import Serial_Number_Reader

/// The 1.7.2 fixes: the Recovery-mode button steps follow Apple's pages, the
/// usbmuxd socket survives a device that drops off, the bug-report export
/// masks cfgutil's spellings, and the helper's own sentence is shown.
@MainActor
@Suite("1.7.2 fixes")
struct Fixes172Tests {

    // MARK: Recovery-mode steps (Apple's pages)

    private typealias Steps = RecoveryModeInstructions

    @Test("iPhone 8, 8 Plus and SE (2nd and 3rd generation) get Volume Up, Volume Down, Side, with Apple's iPhone page",
          arguments: ["iPhone10,1", "iPhone10,4", "iPhone10,2", "iPhone10,5", "iPhone12,8", "iPhone14,6", "iPhone17,3"])
    func iPhoneSteps(identifier: String) throws {
        let steps = Steps.steps(forModelIdentifier: identifier)
        let only = try #require(steps.first)
        #expect(steps.count == 1)
        #expect(only.text.hasPrefix("iPhone 8 or later:"))
        #expect(only.text.contains("Volume Up"))
        #expect(only.text.contains("Volume Down"))
        #expect(only.text.contains("hold the Side button"))
        #expect(!only.text.contains("Home"))
        #expect(only.page == Steps.iPhonePage)
        #expect(only.page.absoluteString == "https://support.apple.com/118106")
        #expect(only.pageTitle == "If you can’t update or restore your iPhone or iPod touch")
    }

    @Test("iPhone 7 gets Top (or Side) and Volume Down held together; iPhone 6s and earlier Home and Top (or Side)")
    func olderIPhoneSteps() throws {
        for identifier in ["iPhone9,1", "iPhone9,4", "iPod9,1"] {
            let steps = try #require(Steps.steps(forModelIdentifier: identifier).first)
            #expect(steps.text.hasPrefix("iPhone 7, iPhone 7 Plus or iPod touch (7th generation):"), "\(identifier)")
            #expect(steps.text.contains("Volume Down button at the same time"))
            #expect(!steps.text.contains("Volume Up"))
            #expect(steps.page == Steps.iPhonePage)
        }
        for identifier in ["iPhone8,1", "iPhone8,4", "iPhone7,2", "iPod7,1"] {
            let steps = try #require(Steps.steps(forModelIdentifier: identifier).first)
            #expect(steps.text.hasPrefix("iPhone 6s or earlier"), "\(identifier)")
            #expect(steps.text.contains("Home button and the Top (or Side) button"))
            #expect(steps.page == Steps.iPhonePage)
        }
    }

    @Test("iPads with a Home button get Home and Top; without, the volume buttons; both with Apple's iPad page")
    func iPadSteps() throws {
        for identifier in ["iPad2,1", "iPad4,1", "iPad5,1", "iPad6,11", "iPad7,5", "iPad11,1", "iPad12,1"] {
            let steps = try #require(Steps.steps(forModelIdentifier: identifier).first)
            #expect(steps.text.hasPrefix("iPad with a Home button:"), "\(identifier)")
            #expect(steps.text.contains("keep holding the Home button"))
            #expect(steps.page == Steps.iPadPage)
        }
        for identifier in ["iPad8,1", "iPad13,18", "iPad16,3"] {
            let steps = try #require(Steps.steps(forModelIdentifier: identifier).first)
            #expect(steps.text.hasPrefix("iPad without a Home button:"), "\(identifier)")
            #expect(steps.text.contains("volume button closest to the Top button"))
            #expect(steps.page == Steps.iPadPage)
        }
        #expect(Steps.iPadPage.absoluteString == "https://support.apple.com/108925")
    }

    @Test("A Mac gets no button steps: only the Mac DFU tips apply to it")
    func macGetsNone() {
        #expect(Steps.steps(forModelIdentifier: "Mac15,6").isEmpty)
        #expect(Steps.steps(forModelIdentifier: "iMac24,1").isEmpty)
    }

    @Test("An unknown model gets every iPhone set and both iPad sets, with one link per Apple page")
    func genericSteps() {
        for identifier in [nil, "Watch7,1"] as [String?] {
            let steps = Steps.steps(forModelIdentifier: identifier)
            #expect(steps.map(\.page) == [Steps.iPhonePage, Steps.iPadPage])
            #expect(steps[0].text.hasPrefix("iPhone 8 or later:"))
            #expect(steps[0].text.contains("iPhone 7, iPhone 7 Plus"))
            #expect(steps[0].text.contains("iPhone 6s or earlier"))
            #expect(steps[1].text.contains("iPad without a Home button:"))
            #expect(steps[1].text.contains("iPad with a Home button:"))
            #expect(steps.allSatisfy { !$0.pageTitle.isEmpty })
        }
    }

    // MARK: No SIGPIPE on the usbmuxd socket

    @Test("A write after the other end closed fails with EPIPE instead of ending the app")
    func noSigPipe() throws {
        var pair: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { close(pair[0]) }
        Usbmux.configureSocket(pair[0])

        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &value, &length) == 0)
        #expect(value != 0)

        close(pair[1])
        let byte: [UInt8] = [0]
        let written = write(pair[0], byte, 1)
        #expect(written == -1)
        #expect(errno == EPIPE)
    }

    // MARK: Masked export

    @Test("A USB action masks the ECID in both spellings and the device's own name")
    func maskedSpellings() {
        let ecid = "001A2B3C4D5E6F70"
        var device = USBDevice(id: 7, mode: .normal, productID: 0x12A8, usbProductName: "iPhone", descriptor: nil,
                               udid: "00008140-\(ecid)", modelInfo: ModelDatabase.shared.model(identifier: "iPhone17,3"),
                               connectedAt: .now)
        device.configurator = ConfiguratorDevice(ecid: Configurator.cfgutilECID(ecid), udid: nil, deviceType: nil, locationID: nil)
        device.lockdownInfo = LockdownDeviceInfo(productType: "iPhone17,3", productVersion: "27.0", buildVersion: "24A1",
                                                 deviceClass: "iPhone", deviceName: "Placeholder’s Phone")
        let target = DeviceActionController.Target(device)
        #expect(target.masked.contains(ecid))
        #expect(target.masked.contains("0x1A2B3C4D5E6F70"))
        #expect(target.masked.contains("Placeholder’s Phone"))
        // Which device it is stays by identifiers only: two phones with the same name aren't the same.
        #expect(!target.identifiers.contains("Placeholder’s Phone"))

        let log = ActivityLog()
        log.recordAction("Couldn’t remove trust", note: "cfgutil: Placeholder’s Phone (0x1A2B3C4D5E6F70) refused.",
                         failed: true, service: "Apple Configurator", devices: target.masked)
        let masked = ActivityLogExport.text(log.entries, masked: true)
        #expect(!masked.contains("Placeholder’s Phone"))
        #expect(!masked.contains("1A2B3C4D5E6F70"))
    }

    @Test("A device name that is part of the model name isn't masked (it would mask every “iPad”)")
    func genericNameNotMasked() {
        var device = USBDevice(id: 8, mode: .normal, productID: 0x12AB, usbProductName: "iPad", descriptor: nil,
                               udid: "00008140-001A2B3C4D5E6F71", modelInfo: ModelDatabase.shared.model(identifier: "iPad16,3"),
                               connectedAt: .now)
        device.lockdownInfo = LockdownDeviceInfo(productType: "iPad16,3", productVersion: "27.0", buildVersion: "24A1",
                                                 deviceClass: "iPad", deviceName: "iPad")
        #expect(!DeviceActionController.Target(device).masked.contains("iPad"))
    }

    // MARK: The helper's own sentence

    @Test("A failed Restart or Enter DFU shows the helper's last line, without osascript's words around it")
    func helperSentenceOnly() {
        let changed = VDMToolPortChanged
        #expect(DeviceActionController.runResult(status: 1, errorText: "0:214: execution error: \(changed) (5)")
                == .failure(changed))
        #expect(DeviceActionController.runResult(
            status: 1, errorText: "0:214: execution error: Port RID 2: Reading the USB-C port failed.\r\(changed) (5)\n")
                == .failure(changed))
        #expect(DeviceActionController.helperMessage("Plain message.") == "Plain message.")
    }

    // MARK: IPSW paths

    @Test("An IPSW in a folder whose name has [ ] * or ? is read (unzip on macOS takes an existing path as is)")
    func ipswPathWithWildcards() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SNR-IPSW-\(UUID().uuidString)")
            .appendingPathComponent("Firmware [test]")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let manifest: [String: Any] = ["ProductVersion": "27.1", "ProductBuildVersion": "24B1",
                                       "SupportedProductTypes": ["iPhone17,3"]]
        let data = try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
        try data.write(to: folder.appendingPathComponent("BuildManifest.plist"))

        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = folder
        zip.arguments = ["-q", "a*?.ipsw", "BuildManifest.plist"]
        try zip.run()
        zip.waitUntilExit()
        #expect(zip.terminationStatus == 0)

        let info = try IPSWInfo.read(from: folder.appendingPathComponent("a*?.ipsw"))
        #expect(info.productVersion == "27.1")
        #expect(info.supportedProductTypes == ["iPhone17,3"])
    }
}
