# Serial Number Reader: watchlist

What this app is waiting for from Apple, Jamf or Microsoft, or must recheck. Check each item when the vendor ships an update.

- **Opaque DFU, "Debug USB" 0x1881 (Apple):** access needs a private Apple entitlement, so the app can only detect presence. If a phantom "Apple Device (DFU)" row ever appears next to a phone in normal mode, 0x1881 also appears outside DFU and the classification needs refining.
- **TLS on the lockdown socket (Apple):** Secure Transport is used because Network.framework can’t start TLS on an open socket. Recheck with each macOS SDK; if Network.framework gains it, move off Secure Transport.
- **Client identity from PEM (Apple):** built with `SecIdentityCreate` via `dlsym`, because no public API builds one from PEM. Recheck with each macOS SDK; if a public API appears, use it.
- **USB-C port chain (Apple):** Restart and Enter DFU depend on undocumented IORegistry properties: `UsbIOPort` and `usb-c-port-number` on the USB root port, and the `Port-USB-C@N` entry under the AppleHPM service (docs/usb-c-port-targeting.md). Apple can rename or drop them in any macOS release. Recheck with one `ioreg` reading at each macOS release; if a property is gone, Restart and Enter DFU are refused everywhere (safe, but unusable).

## Open hardware checks

Not yet confirmed on a real device; Jordy checks them by hand when the hardware is at hand.

- **Classic DFU (0x1227):** Restart from classic DFU through the device's own port, e.g. on a 2018–2020 USB-C iPad Pro.
- **Another host model:** port targeting on another Apple silicon Mac model than the M3 Pro MacBook Pro (one `ioreg` reading, then Restart and Enter DFU).
- **Enter Recovery certificate check:** on iOS 27, Enter Recovery over the paired session, with the device's certificate checked against the pair record (since 2026-10-31).
