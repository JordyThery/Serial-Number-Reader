import Foundation

/// Plain wording for low-level USB failures, each with a next step, for the
/// error line under a device's actions (decided by Jordy on 2026-12-14). The
/// technical line stays in the activity log; only the screen changes. The
/// root helper's output and exit codes are unchanged: it is matched here.
nonisolated enum USBErrorText {
    static let portControllerMissing =
        "This Mac’s USB-C port controller didn’t respond, so nothing was sent. Restart this Mac, then try again."
    static let portNoResponse =
        "The USB-C port didn’t respond. Unplug the cable, plug it in again and try once more."
    static let commandNotAccepted =
        "The device didn’t accept the command. Connect it directly with its USB-C cable, unplug it and plug it in again, then try once more."
    static let helperUnexpected =
        "Something unexpected went wrong on the USB-C port. Unplug the device, plug it in again and try once more."
    static let helperNoMessage =
        "The command didn’t complete. Unplug the device, plug it in again and try once more."
    static let usbDeviceNotOpened =
        "The device couldn’t be opened over USB. Unplug it, plug it in again and try once more."
    static let bootToNormalNotAccepted =
        "The device didn’t accept Boot to Normal. Unplug it, plug it in again and try once more."
    static let usbmuxNotReached =
        "macOS’s service for connected devices didn’t answer. Unplug the device, plug it in again and try once more. If that doesn’t help, restart this Mac."
    static let unexpectedReply =
        "The device gave an answer the app didn’t expect. Unlock the device, keep it connected and try again."
    static let requestRefused =
        "The device refused the request. Unlock it, keep it connected and try again."
    static let secureConnectionFailed =
        "The secure connection to the device failed. Unlock the device, unplug it and plug it in again, then try once more."

    /// The sentence to show for `technical`: a known low-level message gets
    /// its plain wording; anything else (already a plain sentence) is shown
    /// as it is.
    static func plain(_ technical: String) -> String {
        let text = technical.trimmingCharacters(in: .whitespacesAndNewlines)
        for (matches, sentence) in rules where matches(text) { return sentence }
        return technical
    }

    private static func prefix(_ prefixes: String...) -> (String) -> Bool {
        { text in prefixes.contains { text.hasPrefix($0) } }
    }

    /// In order: the first match wins.
    private static let rules: [((String) -> Bool, String)] = [
        // VDMTool.mm (Restart, Enter DFU): finding the port controller.
        (prefix("IOServiceMatching failed", "IOServiceGetMatchingService failed", "IORegistryEntryGetName failed"),
         portControllerMissing),
        // VDMTool.mm: talking to the port.
        (prefix("IOCreatePlugInInterfaceForService failed", "QueryInterface failed", "Reading the USB-C port failed",
                "Couldn’t write the command to the USB-C port", "Couldn’t unlock the USB-C port",
                "Couldn’t prepare the USB-C port", "Port RID "),
         portNoResponse),
        // VDMTool.mm: the device's side.
        (prefix("Couldn’t send the command to the device", "The device rejected the command"), commandNotAccepted),
        (prefix("Something unexpected went wrong"), helperUnexpected),
        // DeviceActionController.runResult: the helper said nothing.
        (prefix("The command failed (exit "), helperNoMessage),
        // RecoveryCommands.m (Boot to Normal).
        (prefix("Couldn’t open the USB device"), usbDeviceNotOpened),
        ({ $0.hasPrefix("The command “") && $0.contains("” failed (0x") }, bootToNormalNotAccepted),
        // Usbmux (Enter Recovery).
        (prefix("Couldn’t reach usbmuxd"), usbmuxNotReached),
        (prefix("The device sent an unexpected reply"), unexpectedReply),
        (prefix("The device refused the request"), requestRefused),
        (prefix("The trusted connection failed"), secureConnectionFailed),
    ]
}
