# Changelog

## 1.9.1 — 2026-12-18

### Changed

- Restore and Revive start only while the device is still connected in
  Recovery or DFU mode. If it was unplugged or left that mode while the
  Restore or Revive window was open, the window says so (VoiceOver reads it
  out) and the button is dimmed.
- Serial Number Reader uses Apple Configurator only when it is Apple’s own,
  signed copy.
- Restart and Enter DFU: after you enter the administrator password, the app
  checks its own copy once more before it runs with administrator rights.
- **File › Export Session…** is now ⇧⌘E, so ⌘E stays available for Use
  Selection for Find.
- The activity log’s empty state and the About window mention Apple Business
  and Apple School Manager lookups, restores and revives.

### Fixed

- When the Mac’s USB-C port controller can’t be read, Restart and Enter DFU
  now say so, instead of asking you to reconnect the cable.
- The asset tag editor closes when the Jamf record is no longer shown (after
  switching connections, for example), so Retry Lookup and Remove from List
  are available again.
- Choosing another IPSW in the Restore window clears the previous file’s
  check at once.
- Only a model identifier and a build number are ever sent to ipsw.me.
- Clearer wording when Enter Recovery can’t find the device, and in the
  Restore window about re-enrollment through Automated Device Enrollment.
- In Demo Mode, the pretend iPhone’s Restore window offers the version it
  already runs.

## 1.9.0 — 2026-12-14

### New

- A notification tells you when a Restore or Revive ends while Serial Number
  Reader is in the background. The app asks for permission the first time
  you start one.
- The last step of a Restore says how long the app waits for the device to
  start up, and has **Stop Waiting**, like the bar after Restart.

### Changed

- The **Identifiers** section, with the serial number, now comes directly
  under Device, above the actions.
- The window title shows the selected device’s model, with its serial number
  (or its mode) below it.
- Serial Number Reader has one main window. Closing it quits the app; during
  a restore it asks first, and if you keep the restore running, the window
  opens again.
- The bars above the device details (restore progress, devices being waited
  for) take at most 40% of the window and scroll beyond that, so the details
  always keep room.
- In Demo Mode, the note that real devices are hidden is at the top of the
  device list.
- The Copy, QR code and asset tag edit buttons are larger and easier to hit.
- A green “back” result stays on screen while VoiceOver is on or its Dismiss
  button has keyboard focus.
- The Restart and Enter DFU confirmation for a running Mac and the Restore
  confirmation have no default button: Return does nothing, Esc cancels. In
  the Revive confirmation, Revive is the default button.
- Errors from the USB connection are worded plainly and say what to try next.
  The technical details stay in the activity log.

## 1.8.0 — 2026-12-14

### New

- **Running Macs:** an Apple silicon Mac that is started up and connected
  with a USB-C cable now appears in the list in **Running** mode, with its
  serial number, ECID and model, also at the login window, in Setup Assistant
  and in macOS Recovery. It is looked up in Jamf as a computer and in Apple
  Business or Apple School Manager, and its asset tag can be edited.
- **Restart and Enter DFU for a running Mac,** over its own USB-C port when it
  is connected directly. The app asks first, naming the Mac by model and serial
  number, because it restarts at once without shutting down.
- After Restart or Restore, a Mac counts as back once it appears in Running
  mode. One that doesn’t appear is reported as sent but not confirmed.
- A Mac that switches between Running and DFU mode keeps one row in the list.
  In DFU mode it keeps the serial number it reported while running, and is
  looked up in Jamf by it.
- **Undo** (Edit › Undo) puts back rows removed with Remove from List or Clear
  Disconnected.
- VoiceOver announces action results, devices connecting and disconnecting,
  and the Jamf result for the selected device.

### Changed

- **Remove Trust** asks for confirmation first.
- The administrator password prompt for Restart and Enter DFU says why the
  password is needed.
- An action’s error now shows only under the device it is about.
- When Jamf refuses the sign-in, the message says plainly that the credentials
  aren’t accepted; the activity log keeps the technical details.
- When the IPSW’s signing status can’t be checked (for example while offline),
  the Restore sheet says so instead of suggesting a beta.
- Esc closes the Restore and Revive sheets, and choosing an IPSW no longer
  blocks the app’s other windows. Failure messages are shown in full.

### Fixed

- A device in the middle of a restore, a Mac included, now shows as
  **Restoring**, named as what it is, with no actions offered, whichever app
  runs the restore. A Mac was shown as an iPhone in Normal mode.
- Retry Lookup while the asset tag was being edited could empty the field, and
  saving it then cleared the asset tag in Jamf.

## 1.7.3 — 2026-12-03

### Changed

- Requests to Jamf identify Serial Number Reader by name and version, as Jamf
  recommends.

### Fixed

- When a server answers an error with a web page, the error message no longer
  shows the page’s code; the activity log still keeps the full answer.

## 1.7.2 — 2026-11-28

### Fixed

- **The button steps for Recovery mode are correct for every iPhone:** iPhone
  8, iPhone 8 Plus and iPhone SE (2nd and 3rd generation) now get the Volume
  Up, Volume Down, Side button steps, as on Apple’s page, and iPhone 7 and
  iPhone 6s or earlier get their own steps. The steps for iPads with a Home
  button follow Apple’s page too, and each set of steps links Apple’s page. A Mac in DFU mode no longer shows steps that lead to macOS
  Recovery; the DFU tips for a Mac stay.
- The app no longer quits when a device is unplugged or restarts at the
  moment the app is reading it.
- Restoring a Mac whose model the app doesn’t know yet no longer ends as
  failed when the Mac starts up out of sight; the app says it can’t confirm
  the Mac came back. A device that is still in Recovery or DFU mode after
  the restore is reported as failed.
- When Restart or Enter DFU fails, the message is the app’s own sentence,
  without technical codes around it.
- “Export for Bug Report…” also masks a device’s ECID in both of the ways
  Apple Configurator writes it, and the device’s own name, for USB actions,
  Restore and Revive.
- A result in the bar above the device details that you dismiss while the
  pointer rests on it no longer keeps a check running in the background.
- Several devices plugged in at once no longer slow down lookups and
  restores while the app reads them.

## 1.7.1 — 2026-11-11

### Fixed

- **Deleting a connection or an Apple account whose Keychain item can’t be
  removed** (for example while the Keychain is locked) now keeps the
  connection and says why, instead of removing it from the list and leaving
  its secret behind in the Keychain. Unlock the Keychain and delete it again.

## 1.7.0 — 2026-11-11

### New

- **Restart and Enter DFU go only to the selected device’s own USB-C port.**
  A charger, a display or another device on another port no longer blocks
  them, and they’re offered for every device connected directly to the Mac.
  A device behind a hub, dock or adapter is refused, with the advice to
  connect it directly. When the app can’t tell which port a device is on,
  the buttons are dimmed with the reason before any password is asked.
- **Success only once the device is back:** after Restart, Enter DFU and
  Restore, the app waits until the same device appears again in the expected
  mode, and says clearly when it doesn’t come back. After Restart and Enter
  DFU, a bar above the details names the device, says how long the app waits,
  and has a Stop Waiting button; other devices can be used meanwhile. A
  device that came back is shown for a few seconds; a result that needs your
  attention stays until you dismiss it. A restarted iPhone or iPad that stays
  locked shows “Sent; unlock the device to see it again” instead of an
  error. When a device doesn’t confirm Restart or Enter DFU, the app watches
  for it for 30 seconds before reporting a problem.
- **Mac DFU tips:** for a Mac in Recovery, the Actions section explains that DFU mode
  works through the Mac’s DFU port, with a link to Apple’s page that shows
  where it is, and to click Allow when your Mac asks to allow the accessory
  to connect.
- The Apple Business or Apple School Manager section says what an incomplete
  Apple account is missing, with a button to open Settings.

### Changed

- Restart and Enter DFU are unavailable on an Intel Mac and while the app runs
  under Rosetta, with the reason shown, instead of asking for a password first.
- **Export for Bug Report…** in the activity log also masks Apple’s order
  number and the reseller’s ID.
- A device management service added in Apple Business or Apple School
  Manager since the app last read the list is shown by its name.

### Fixed

- When the saved Apple accounts can’t be read, the Jamf connections still
  load, and the other way round. Nothing is saved over the list that can’t
  be read, and Settings › Connections says which one it is.

## 1.6.0 — 2026-11-10

### New

- **Apple Business and Apple School Manager lookup** (optional): once a
  device’s serial number is known, the app looks it up in your organization
  and shows its model, product family, status, assigned device management
  service, order number, purchase source, date added and AppleCare coverage,
  with a link to open Apple Business or Apple School Manager. Two new columns
  in the session export show the status and the device management service.
  Contributed by [Everette G. Allen](https://github.com/everetteallen).
- Add an Apple account in **Settings › Connections**, next to your Jamf
  connections. The app contacts Apple only once an Apple account is saved,
  and only reads. With an Apple account saved, a second picker in the
  toolbar and the **Connection** menu choose the account in use.
- Demo Mode includes a sample Apple Business organization.

## 1.5.0 — 2026-11-03

### New

- **Device menu** with the selected device’s actions: Enter Recovery, Boot to
  Normal, Restart, Enter DFU, Restore…, Revive…, Remove Trust, Retry Lookup
  (⌘R) and Remove from List (⌘⌫). The Delete key also removes a disconnected
  device from the list.
- **The first Apple silicon Macs are recognized**: MacBook Air, 13-inch
  MacBook Pro, Mac mini and iMac with M1 (2020–2021), and the 2021 14- and
  16-inch MacBook Pro. In Recovery and DFU they show their model, and a
  Restore can use a specific IPSW.
- When Jamf asks the app to wait before trying a request again, a bar above
  the device details says so, with a Stop button.
- The Restore and Revive windows can be resized.

### Fixed

- Macs are found again on Jamf Pro servers older than 11.30, and their asset
  tag can be saved.
- An iPhone or iPad that isn’t in Jamf Pro shows “No match” again with an API
  client that can read only mobile devices.
- A saved server address that starts with http:// now says “Use an https://
  address.” Changing it to https:// in Settings keeps the stored secret.
- If the Keychain couldn’t be read when the app first converted the settings
  of an earlier version, the conversion now tries again at the next launch
  instead of leaving the connection without its secret, and Settings ›
  Connections says why the connection isn’t there yet.
- After you remove a device from the list, the device next to it is selected
  instead of the newest one.
- Text that wasn’t readable enough, such as errors, warnings and the Managed
  state, is now shown in the standard text color with a colored symbol. The
  mode badges use stronger contrast too.

### Changed

- The Power section is now called Actions, with a shorter explanation. Its
  buttons wrap onto a second line in a narrow window instead of being cut off.
- Clear Disconnected has a new icon: it only tidies the list, nothing is
  deleted.
- Remove from List waits while you edit the asset tag, and the Device menu is
  dimmed while the Restore or Revive window is open.
- Settings no longer has a General tab; the app follows the Mac’s Light or
  Dark appearance.
- A Keychain that can’t be read is reported as such, instead of as “No Jamf
  connection in use.”

## 1.4.0 — 2026-10-31

### New

- **Saved connections.** Settings › Connections holds several Jamf Pro, Jamf
  Platform API and Jamf School connections; the picker in the toolbar and the
  Connection menu switch between them. Settings from earlier versions are
  converted once, automatically.
- **Activity log** (Window › Activity Log, ⇧⌘L): every sign-in, lookup, asset
  tag change, connection test and USB action, with an export for bug reports
  that masks serial numbers, UDIDs and ECIDs.
- **Demo Mode**: a pretend iPhone and sample Jamf servers, without a device or
  a tenant. Nothing is sent to a device or a tenant.
- **Clear Disconnected** is also in the File menu.

### Changed

- **Restart and Enter DFU only work while nothing else is connected to
  another USB-C port of your Mac.** Unplug any other device, hub or dock, and
  also a USB-C charger: on a MacBook that charges over USB-C, unplug the
  charger first. Charging with MagSafe is fine. If something else is
  connected, the app asks for the administrator password and then says it
  didn’t send the command; nothing happens to any device. The reason: the
  command goes to a port, not to a device, and could otherwise reach a device
  the app can’t see, such as a locked iPhone or another Mac on a cable.
- **Before asking for the administrator password**, Restart and Enter DFU
  check that the app on disk is the signed app that is running. If it isn’t,
  the app says so and asks for nothing.
- **A Restore with a specific IPSW needs a known model.** When the device’s
  model is unknown, the IPSW can’t be checked, so the sheet says so and only
  the latest version can be installed. It used to say the IPSW "supports this
  device".
- **Enter Recovery over a trusted connection checks the device’s
  certificate** against this Mac’s pairing record, and refuses anything else.
- **No USB action starts while a Restore or Revive runs**, and no Restore or
  Revive while an action runs, also outside the detail view.
- Test Connection says "Connected · Jamf Pro" (or Jamf School), like the other
  apps.
- Clearer, consistent wording: "No Jamf connection in use" instead of "not
  configured", the same words for a missing serial number in the list and in
  the details, "Jamf Name" for the name in Jamf, and messages written as
  sentences.

### Fixed

- **A Mac in DFU is found in Jamf Pro.** It is looked up by its UDID as a
  computer when no mobile device matches; it used to show "No matching device".
- **Boot to Normal reports success** whenever the device detaches on the final
  reboot, whatever error code the send returns.
- **The CSV export includes the UDID of a DFU device** identified through
  Apple Configurator, as the details show it.
- Error messages from the device no longer include the device’s whole reply,
  which could hold its identifiers.
- The quit warning during a Revive says "revive", and its Quit Anyway button
  is marked as destructive.
- Long-running USB work no longer ties up the threads the rest of the app
  uses, and a chatty helper can’t stall on a full output pipe.

### Fixes found by the release check

- **After saving an asset tag, the app shows what Jamf stored.** It used to
  show the value as typed; now it reads the record back after the save (if
  that read fails, it shows the saved value as before).
- **An asset tag saved while switching connections no longer shows up under
  the new connection.** The save still goes to the server that was in use, but
  its result isn’t put in the new connection’s list.
- **A refused Restore or Revive says why.** The sheet closed without a word
  when the restore couldn’t start (another one still running, or a real device
  while Demo Mode is on); now it stays open with a message.
- **Demo Mode never asks ipsw.me.** Opening Restore on the pretend iPhone
  checked Apple’s signing status for its model online; it now shows a made-up
  signed release ("26.0"). Under tests no lookups are made at all.
- **The unit tests always start with Demo Mode off.** A switch left on in the
  test host’s settings by an earlier run could turn it on for one run.
- **The tests leave no settings files behind.** Each run left an empty
  settings file per test in `~/Library/Preferences`; their settings now live in
  a temporary folder instead. An empty template test was removed.
- The project no longer lists a leftover `SerialNumberReaderUITests` folder
  from a first attempt at adding the UI test target.

## 1.3 — 2026-10-25

- **Restore and Revive** for devices in DFU or Recovery mode, through Apple
  Configurator, with the IPSW checked against the model and Apple’s signing
  status before anything is erased.
- **Jamf School** support alongside Jamf Pro.
- **Enter Recovery on iOS 27 and later** over a trusted connection, and
  **Remove Trust**.
- **DFU identification** (model, ECID and UDID) through Apple Configurator.

## 1.2 — 2026-10-23

- **Jamf Platform API** connections, scoped to a platform environment.
- Model, OS version and device name for booted devices.
- **Session export** as CSV, and Copy All Serial Numbers.

## 1.1.1 — 2026-10-15

- Update checker: a daily check for a new release on GitHub, and Check for
  Updates… in the app menu.

## 1.1 — 2026-10-07

- **Enter Recovery** and **Boot to Normal** without pressing buttons on the
  device.
- Restart and Enter DFU are disabled while more than one device is connected.

## 1.0 — 2026-10-07

- First public release: serial numbers of iPhones and iPads in Normal,
  Recovery and DFU mode, Jamf Pro lookup with an editable asset tag, and
  Restart / Enter DFU over USB-C.
