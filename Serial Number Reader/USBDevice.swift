import Foundation

/// How a connected Apple device is enumerating on USB.
nonisolated enum DeviceMode: String, Sendable {
    case recovery = "Recovery"
    case dfu = "DFU"
    /// A booted iPhone or iPad.
    case normal = "Normal"
    /// A running Apple silicon Mac on a USB-C cable: macOS (desktop, login
    /// window, locked, lid closed), Setup Assistant or macOS Recovery, which
    /// look the same over USB. Restart and Enter DFU only, after a
    /// confirmation (decided by Jordy, 2026-12-14).
    case running = "Running"
    /// A device in the restore OS (0x12AC), mid-restore: a Mac, iPhone or
    /// iPad, whoever runs the restore.
    case restoring = "Restoring"

    /// Whether the app offers Restart and Enter DFU (USB-C power delivery,
    /// behind the port check) in this mode: not while restoring.
    var offersPowerActions: Bool { self != .restoring }

    /// Whether the app offers the other USB actions (Enter Recovery, Boot to
    /// Normal, Restore, Revive, Remove Trust) in this mode: not to a running
    /// Mac, nor while restoring.
    var offersOtherUSBActions: Bool {
        switch self {
        case .recovery, .dfu, .normal: true
        case .running, .restoring: false
        }
    }

    /// Whether a Restore or Revive may start in this mode: Recovery or DFU
    /// only. Checked by the sheets and again by `RestoreController` right
    /// before it starts Apple Configurator.
    var acceptsRestore: Bool { self == .recovery || self == .dfu }
}

/// What to look up in Jamf Pro or Jamf School for a given device.
nonisolated enum JamfQuery: Hashable, Sendable {
    case serialNumber(String)
    case udid(String)
}

/// Whether a Jamf Pro lookup that finds no mobile device also asks for a
/// computer, which needs "Read Computers".
nonisolated enum ComputerLookup: Hashable, Sendable {
    /// Not a Mac: an iPhone-only API client must still see "No match", and
    /// nothing refused lands in the activity log.
    case skip
    /// A Mac, or a device in Recovery or DFU whose model isn't known.
    case always
}

/// An Apple device currently connected over USB, as published by `USBDeviceMonitor`.
nonisolated struct USBDevice: Identifiable, Equatable, Sendable {
    /// IORegistry entry ID — stable for the lifetime of the connection.
    let id: UInt64
    let mode: DeviceMode
    let productID: Int
    let usbProductName: String?
    /// Parsed descriptor fields (Recovery/DFU only).
    let descriptor: ParsedDescriptor?
    /// Normalized UDID (Normal mode only).
    let udid: String?
    /// Model resolved from CPID/BDID (Recovery/DFU) or from the model
    /// identifier a booted device reports.
    var modelInfo: ModelInfo?
    /// Values read from a booted device before pairing (Normal mode only);
    /// nil until read, or when the device didn't answer.
    var lockdownInfo: LockdownDeviceInfo? = nil
    /// USB location ID from the IORegistry; links DFU devices to Configurator.
    var locationID: UInt32? = nil
    /// The device as Apple Configurator reports it, when identified — the only
    /// source of identifiers for "Debug USB" DFU devices.
    var configurator: ConfiguratorDevice? = nil
    /// Whether this Mac holds a pairing for the device (Normal mode only).
    var isTrusted = false
    let connectedAt: Date
    /// False once the device has been unplugged; the entry stays in the list
    /// (cached) until the user removes it.
    var isConnected: Bool = true
    var disconnectedAt: Date? = nil
    /// The serial number in the USB serial string (a running Mac only).
    var usbSerialNumber: String? = nil
    /// The ECID the IORegistry lists for the device (a running or restoring
    /// Mac), 16 hex digits.
    var registryECID: String? = nil

    /// The serial number this device reported in its earlier mode, when the
    /// same ECID showed it changed mode (a running Mac that entered DFU
    /// mode, `USBDeviceMonitor.mergeModeChange`). Never guessed: only with
    /// an ECID match.
    var serialFromEarlierMode: String? = nil

    var serialNumber: String? { descriptor?.serialNumber ?? usbSerialNumber ?? serialFromEarlierMode }

    /// 16 hex digits, from the USB descriptor, the IORegistry or Configurator.
    var ecid: String? {
        descriptor?.ecid ?? registryECID ?? configurator.flatMap { Configurator.normalizedECID($0.ecid) }
    }

    /// UDID for display and Jamf lookups: from a booted device's USB
    /// descriptor or from Configurator, and otherwise derived from the chip
    /// ID and ECID (Configurator reports no UDID in DFU).
    var displayUDID: String? {
        udid
            ?? configurator?.udid.flatMap(DescriptorParser.normalizedUDID)
            ?? derivedUDID
    }

    /// From the A12 onward (and on Apple silicon Macs) the UDID is
    /// "<chip ID, 8 hex>-<ECID, 16 hex>". Older devices use a hash that can't
    /// be derived, so nothing is returned for them.
    private var derivedUDID: String? {
        guard let ecid, let normalizedECID = Configurator.normalizedECID(ecid) else { return nil }
        let chip = descriptor?.cpid.flatMap { UInt32($0, radix: 16) }
            ?? modelInfo.flatMap { ModelDatabase.shared.chipID(forIdentifier: $0.identifier) }
        guard let chip, Self.usesChipECIDUDID(chip) else { return nil }
        return String(format: "%08X-%@", chip, normalizedECID)
    }

    /// A12 (0x8020) and later, plus the Mac-only chips in 0x6000–0x6FFF
    /// (M1 Pro and later variants).
    static func usesChipECIDUDID(_ chip: UInt32) -> Bool {
        chip >= 0x8020 || (0x6000...0x6FFF).contains(chip)
    }

    /// The ECID in the form cfgutil's `-e` option takes. Booted devices with
    /// a modern UDID carry it after the hyphen ("00008130-<ECID>").
    var configuratorECID: String? {
        if let configurator { return configurator.ecid }
        if let ecid, let normalized = Configurator.normalizedECID(ecid) {
            return Configurator.cfgutilECID(normalized)
        }
        if let udid, let hyphen = udid.firstIndex(of: "-"),
           let normalized = Configurator.normalizedECID(String(udid[udid.index(after: hyphen)...])) {
            return Configurator.cfgutilECID(normalized)
        }
        return nil
    }

    /// Stable identity for a physical device, used to clear its own stale
    /// disconnected rows when it reconnects. Nil for opaque DFU devices, which
    /// expose no identifiers at all.
    var identityKey: String? { serialNumber ?? displayUDID ?? ecid }

    /// True for newer devices whose DFU mode enumerates as a locked-down
    /// "Debug USB" function that exposes no identifiers at all.
    var isOpaqueDFU: Bool { mode == .dfu && descriptor == nil }

    /// Human-readable model string for list rows.
    var modelDisplayName: String {
        if let modelInfo { return modelInfo.displayName }
        if let descriptor, descriptor.cpid != nil || descriptor.bdid != nil {
            return "Unknown (CPID \(descriptor.cpid ?? "?") / BDID \(descriptor.bdid ?? "?"))"
        }
        // "Debug USB" would be confusing as a model name.
        if isOpaqueDFU { return "Apple Device" }
        return usbProductName ?? "Apple Device"
    }

    /// A Recovery descriptor without a serial (sidebar and detail).
    static let noSRNM = "Not reported: the descriptor has no SRNM field"

    /// What this row shows in the serial column when no Jamf data is available yet.
    var serialStatusText: String {
        switch mode {
        case .recovery:
            return serialNumber ?? Self.noSRNM
        case .dfu:
            return "Not readable in DFU mode"
        case .normal:
            return "Waiting for the Jamf lookup"
        case .running:
            return serialNumber ?? "Not reported over USB"
        case .restoring:
            return Self.notReadableWhileRestoring
        }
    }

    /// A device in the restore OS reports its chip ID and ECID, not its serial.
    static let notReadableWhileRestoring = "Not readable during the restore"

    /// Named "Mac" on USB: a running Mac, or a Mac in the restore OS.
    var isMacByUSBName: Bool {
        usbProductName?.trimmingCharacters(in: .whitespaces) == USBDeviceMonitor.macProductName
    }

    /// What it is, in words: "Mac", "iPad", "iPhone" or "device".
    var kindName: String {
        if modelInfo?.isMac == true || isMacByUSBName { return "Mac" }
        let name = modelInfo?.identifier ?? usbProductName ?? ""
        if name.localizedCaseInsensitiveContains("ipad") { return "iPad" }
        if name.localizedCaseInsensitiveContains("iphone") { return "iPhone" }
        return "device"
    }

    /// Whether its Jamf Pro lookup also looks for a computer: whenever it
    /// could be a Mac. A running Mac always is (a restoring device isn't
    /// looked up). Otherwise a known
    /// model decides (a Mac: yes; an iPhone or iPad: no). Without one, a
    /// device in Recovery or DFU may be a Mac newer than the model list, so it
    /// is looked for; a device in Normal mode is a booted iPhone or iPad (a
    /// running Mac is in Running mode).
    var computerLookup: ComputerLookup {
        switch mode {
        case .running: .always
        case .restoring: isMacByUSBName ? .always : .skip
        case .recovery, .dfu: modelInfo.map { $0.isMac ? .always : .skip } ?? .always
        case .normal: modelInfo?.isMac == true ? .always : .skip
        }
    }

    /// The Jamf Pro or Jamf School lookup this device supports, if any.
    var jamfQuery: JamfQuery? {
        switch mode {
        case .recovery:
            if let serialNumber { return .serialNumber(serialNumber) }
            return nil
        case .dfu:
            // The serial from its earlier mode (a running Mac, same ECID).
            if let serialFromEarlierMode { return .serialNumber(serialFromEarlierMode) }
            // Only once Configurator has identified it: the UDID makes a DFU
            // device findable in Jamf, which in turn reveals its serial.
            if let udid = displayUDID { return .udid(udid) }
            return nil
        case .normal:
            if let udid { return .udid(udid) }
            return nil
        case .running:
            // The serial from the USB serial string, looked up as a computer.
            if let serialNumber { return .serialNumber(serialNumber) }
            return nil
        case .restoring:
            // Its chip-ID-and-ECID UDID isn't the one Jamf keeps for a Mac.
            return nil
        }
    }
}

/// Model-specific button steps to put a device into Recovery mode (where the
/// serial number becomes readable), from DFU or from a booted state. Each set
/// follows Apple's own page and links it (tips say only what a public Apple
/// page supports): "If you can't update or restore your iPhone or iPod touch"
/// (support.apple.com/118106) and "If you can't update or restore your iPad"
/// (support.apple.com/108925). A Mac gets none: its Recovery steps lead to
/// macOS Recovery, which over USB looks the same as a running Mac (Running
/// mode), not this app's Recovery mode (0x1281, the low-level stage seen
/// during a restore); only the Mac DFU tips stay.
nonisolated enum RecoveryModeInstructions {

    /// One set of steps and the Apple page it follows.
    struct Steps: Equatable {
        let text: String
        let pageTitle: String
        let page: URL
    }

    static let iPhonePage = URL(string: "https://support.apple.com/118106")!
    static let iPadPage = URL(string: "https://support.apple.com/108925")!

    /// iPad families with a Home button (the first iPads to iPad Air 2 and
    /// mini 4, iPad Pro 2015–2017, iPad 5th–9th gen, Air 3, mini 5).
    private static let homeButtoniPadMajors: Set<Int> = [1, 2, 3, 4, 5, 6, 7, 11, 12]

    /// The steps for this model; empty for a Mac. The model can come from
    /// lockdown's ProductType, so an iPhone older than the model list knows
    /// (iPhone 7, iPhone 6s and earlier) gets its own steps.
    static func steps(forModelIdentifier identifier: String?) -> [Steps] {
        guard let identifier else { return genericSteps }

        if identifier.hasPrefix("iPhone") || identifier.hasPrefix("iPod") {
            let isPod = identifier.hasPrefix("iPod")
            let major = Int(identifier.dropFirst(isPod ? 4 : 6).prefix(while: \.isNumber)) ?? 0
            let text: String
            if isPod {
                // iPod touch (7th generation) is iPod9,1; earlier ones have the iPhone 6s steps.
                text = major >= 9 ? iPhone7Text : iPhone6sOrEarlierText
            } else if major >= 10 {
                text = iPhone8OrLaterText
            } else if major == 9 {
                text = iPhone7Text
            } else if major >= 1 {
                text = iPhone6sOrEarlierText
            } else {
                return genericSteps
            }
            return [Steps(text: text, pageTitle: iPhonePageTitle, page: iPhonePage)]
        }

        if identifier.hasPrefix("iPad") {
            let major = Int(identifier.dropFirst("iPad".count).prefix(while: \.isNumber)) ?? 0
            return [Steps(text: homeButtoniPadMajors.contains(major) ? iPadWithHomeButton : iPadWithoutHomeButton,
                          pageTitle: iPadPageTitle, page: iPadPage)]
        }

        if ModelInfo(identifier: identifier, marketingName: nil).isMac {
            return []
        }

        return genericSteps
    }

    private static let iPhonePageTitle = "If you can’t update or restore your iPhone or iPod touch"
    private static let iPadPageTitle = "If you can’t update or restore your iPad"

    private static let iPhone8OrLaterText = """
        iPhone 8 or later:
        1. Press and quickly release the Volume Up button.
        2. Press and quickly release the Volume Down button.
        3. Press and hold the Side button until you see the “Connect to computer” screen.
        """

    private static let iPhone7Text = """
        iPhone 7, iPhone 7 Plus or iPod touch (7th generation):
        1. Press and hold the Top (or Side) button and the Volume Down button at the same time.
        2. Keep holding them until you see the “Connect to computer” screen.
        """

    private static let iPhone6sOrEarlierText = """
        iPhone 6s or earlier, including iPhone SE (1st generation), or iPod touch (6th generation) or earlier:
        1. Press and hold the Home button and the Top (or Side) button at the same time.
        2. Keep holding them until you see the “Connect to computer” screen.
        """

    private static let iPadWithoutHomeButton = """
        iPad without a Home button:
        1. Press and quickly release the volume button closest to the Top button.
        2. Press and quickly release the volume button farthest from the Top button.
        3. Press and hold the Top button until you see the Recovery mode screen.
        """

    private static let iPadWithHomeButton = """
        iPad with a Home button:
        1. Press and hold the Home button and the Top button at the same time.
        2. When the iPad turns off, release the Top button, but keep holding the Home button until you see the Recovery mode screen.
        """

    /// A model that isn't known: every iPhone and iPad set, one link per page.
    private static let genericSteps = [
        Steps(text: [iPhone8OrLaterText, iPhone7Text, iPhone6sOrEarlierText].joined(separator: "\n\n"),
              pageTitle: iPhonePageTitle, page: iPhonePage),
        Steps(text: iPadWithoutHomeButton + "\n\n" + iPadWithHomeButton, pageTitle: iPadPageTitle, page: iPadPage),
    ]
}
