# Serial Number Reader: watchlist

What this app is waiting for from Apple, Jamf or Microsoft, or must recheck. Check each item when the vendor ships an update.

- **Opaque DFU, "Debug USB" 0x1881 (Apple):** access needs a private Apple entitlement, so the app can only detect presence. If a phantom "Apple Device (DFU)" row ever appears next to a phone in normal mode, 0x1881 also appears outside DFU and the classification needs refining.
- **TLS on the lockdown socket (Apple):** Secure Transport is used because Network.framework can’t start TLS on an open socket. Recheck with each macOS SDK; if Network.framework gains it, move off Secure Transport.
  - Rechecked 2026-12-18 in the macOS 27.3 SDK (Xcode 27.3): Network.framework's headers and Swift interface still have no way to adopt an open socket or start TLS on an existing connection (no file-descriptor or start-TLS API). Unchanged: Secure Transport stays.
- **Client identity from PEM (Apple), closed 2026-12-18:** the identity was built with `SecIdentityCreate` via `dlsym`, as no public API seemed to build one from PEM. The macOS 27.3 SDK (Xcode 27.3) declares `SecIdentityCreate(allocator, certificate, privateKey)` in the public `Security/SecIdentity.h`, available from macOS 10.12, not deprecated. The app now calls it directly (decided by Jordy on 2026-12-18); the `dlsym` lookup is gone. The app's minimum is macOS 14.0, well after 10.12, so no availability check is needed. The certificate and key are still read with `SecCertificateCreateWithData` and `SecKeyCreateWithData` from the PEM decoded to DER.
- **USB-C port chain (Apple):** Restart and Enter DFU depend on undocumented IORegistry properties: `UsbIOPort` and `usb-c-port-number` on the USB root port, and the `Port-USB-C@N` entry under the AppleHPM service (docs/usb-c-port-targeting.md). Apple can rename or drop them in any macOS release. Recheck with one `ioreg` reading at each macOS release; if a property is gone, Restart and Enter DFU are refused everywhere (safe, but unusable).
  - Read 2026-12-26 on macOS 27.3.1 (M3 Pro MacBook Pro), one `ioreg` reading without a device connected: all six USB root ports (`usb-drd0/1/2-port-hs` and `-ss`) still have `UsbIOPort` and `usb-c-port-number` (1, 2, 3). Each `UsbIOPort` path resolves to an existing `Port-USB-C@N` with the matching N, and walking up reaches exactly one AppleHPM service: @1 → RID 0, @2 → RID 1, @3 → RID 2, as in docs/usb-c-port-targeting.md (MagSafe still RID 5). Unchanged. Still open for 27.3.1, needs a connected device: that a device's direct parent is its root port and that the port then reports a connection (`ConnectionActive`), i.e. the full chain the app checks before Restart and Enter DFU, and the commands themselves.

- **Running Mac on USB, 0x1901–0x1905 "Mac" (Apple):** undocumented by Apple; known from Linux (`cdc_ncm`) and usbmuxd, where 0x1901–0x1905 is named "Apple silicon restore" but observed as a running Mac. The model comes from the USB device version (BCD of the model identifier's numbers). If Apple changes the product ID, the name "Mac", the serial string or the device version in a macOS release, the Mac disappears from the list or loses its model (safe: no actions either way). Recheck with one System Information reading at each macOS release.
  - 2026-12-26: still to be checked on macOS 27.3.1; needs a second Mac connected over USB-C.
- **Jamf School API protocol version (Jamf):** the app's Jamf School lookups and asset-tag edits (through JTKit's `JamfSchool.Client`: `api/devices`, `api/devices/{udid}` and its asset-tag update) send no `X-Server-Protocol-Version` header, so Jamf School answers with protocol version 1, the version their shapes were verified against. Jamf recommends always sending the header (developer.jamf.com/developer-guide/docs/jamf-school). Requests rely on protocol version 1 by default; compare with version 3 when Jamf School's API changes (a live comparison on the read-only Jamf School tenant first; the change itself belongs in JTKit).

## Checked on hardware

- **Running Mac (checked by Jordy, 2026-12-14):** a MacBook Air (Mac15,12) on macOS 27.2.1, seen from another Apple silicon Mac over USB-C, and the reverse direction with a Mac17,3. In every state below it was 0x1905, USB name "Mac", the serial number in the USB serial string, the ECID in the IORegistry, and the device version giving the model (0x1512, 0x1703):
  - desktop;
  - FileVault login window after a restart, before anyone signed in;
  - Setup Assistant right after a restore, never set up;
  - lid closed (stays listed, unchanged);
  - macOS Recovery (identical to the desktop: the app can't tell them apart, so Running covers both);
  - the other direction (whichever Mac ends up as the USB device appears).
  - Shut down: not listed.
  - During a restore run by this app: 0x12AC, name "Mac", the same device version, the chip ID and ECID in the serial string and no serial number (Restoring mode).
- **Restart and Enter DFU of a running Mac (checked by Jordy, 2026-12-14, app 1.8.0 in development):** the same MacBook Air (Mac15,12, macOS 27.2.1), from an Apple silicon Mac over USB-C, connected directly:
  - Restart: the Mac restarted at once and came back in Running mode with the same ECID; green.
  - Enter DFU: worked on every USB-C port tried, not only the port Apple's DFU instructions name; "Debug USB" appeared well within the 30 seconds; Apple Configurator gave it the same ECID; green.
  - The Device menu shows the same confirmation as the buttons, and works.
- **One row per Mac across Running and DFU mode (checked by Jordy, 2026-12-14, app 1.8.0 in development):** the same MacBook Air, with Apple Configurator installed:
  - Enter DFU: the bar said the Mac "is in DFU mode", green; the list kept one row for it, in DFU mode, with the serial number carried over from Running mode and the DFU Mode note saying where it came from; the selection stayed on the Mac.
  - Restart from DFU: back to one Running row for the Mac.

## Open hardware checks

Not yet confirmed on a real device; Jordy checks them by hand when the hardware is at hand.

- **Classic DFU (0x1227):** Restart from classic DFU through the device's own port, e.g. on a 2018–2020 USB-C iPad Pro.
- **Another host model:** port targeting on another Apple silicon Mac model than the M3 Pro MacBook Pro (one `ioreg` reading, then Restart and Enter DFU).
- **Enter DFU of a running Mac without Apple Configurator:** whether Debug USB has the same USB location ID as the running Mac had (the orange note's "same USB port"); checked only with Configurator, which made it green.
- **Running Mac on M1:** an M1 Mac was reported publicly as 0x1903 instead of 0x1905; the app recognizes 0x1901–0x1905, but no M1 Mac has been seen yet (nor 0x1901, 0x1902 or 0x1904).
- **Enter Recovery certificate check:** on iOS 27, Enter Recovery over the paired session, with the device's certificate checked against the pair record (since 2026-10-31).
