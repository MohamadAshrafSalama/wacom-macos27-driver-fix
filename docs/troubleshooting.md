# Troubleshooting

Symptoms that look alike but have different causes. Run `bash diagnose.sh`
first; it tells most of these apart on its own.

## Nothing works and the tablet is not in diagnose.sh output

`diagnose.sh` reports `TABLET: NOT DETECTED` when no device with Wacom's USB
vendor ID (`0x056a`) is attached.

Check the cable and the port before anything else. A disconnected tablet
produces the same "the tablet driver is not responding" message as a broken
driver, and USB-C cables that only carry power are a common cause. Some cheap
hubs also fail to pass HID through.

Verify by hand:

```
ioreg -p IOUSB -l -w0 | grep '"idVendor" = 1386'
hidutil list | grep 0x56a
```

`system_profiler SPUSBDataType` is unreliable on macOS 27 and can return nothing
at all even with devices attached. Do not use it to decide whether the tablet is
connected.

## Crash reports every few seconds

Look at the newest one:

```
ls -lat ~/Library/Logs/DiagnosticReports | grep -iE "wacom|tablet" | head
```

### SIGKILL (Code Signature Invalid)

```
"signal": "SIGKILL (Code Signature Invalid)"
"namespace": "CODESIGNING", "indicator": "Invalid Page"
```

The binary was edited and not re-signed, or was re-signed by something that is
not Apple's `codesign`. macOS terminates the process the moment it executes a
modified page.

Confirm and fix:

```
which codesign                        # must be /usr/bin/codesign
/usr/bin/codesign --verify --strict "/Applications/Wacom Tablet.localized/Wacom Center.app"
sudo bash patch.sh
```

If `which codesign` returns something under `miniforge3`, `miniconda3`,
`anaconda3` or `homebrew`, that is the cause of the original failure. Rename it:

```
mv ~/miniforge3/bin/codesign ~/miniforge3/bin/codesign-sigtool
```

Disabling conda's auto-activation also works, but only for new shells, and
`sudo` may still pass the old `PATH` through:

```
conda config --set auto_activate_base false
```

## No crash reports, but the driver restarts constantly

A process that exits cleanly produces no crash report. Watch the PID:

```
for i in $(seq 1 10); do pgrep -x WacomTabletDriver; sleep 2; done
```

A different PID each time means it is starting, failing a check, and quitting.
Almost always a missing Accessibility permission. See "The one manual step" in
the README.

Confirm which permissions exist (needs Full Disk Access for your terminal):

```
sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" \
  "select service, client, auth_value from access where client like '%acom%';"
```

`auth_value` of 2 means granted. `com.wacom.wacomtablet` is `WacomTabletDriver`
and is the one that matters.

## Permission is granted but the dialog keeps appearing

The entry in the list refers to the previous signature. Re-signing changes the
code identity, so an old entry stays visible and enabled while matching nothing.

Remove it with the minus button and add it again. Toggling it off and on does
not help.

If it still returns, reset the entries and start over:

```
sudo tccutil reset Accessibility com.wacom.wacomtablet
sudo tccutil reset Accessibility com.wacom.IOManager
sudo tccutil reset ListenEvent   com.wacom.wacomtablet
```

`tccutil` can only reset. There is no supported way to grant a permission from
the command line.

## Gatekeeper says the developer is unidentified, or the name is "(null)"

Expected. Ad-hoc signatures have no Team ID and no developer name, so macOS has
nothing to display. Choose Open Anyway.

If no Open Anyway button appears, open System Settings, Privacy & Security, and
scroll to the bottom. A button appears there for a few minutes after a blocked
launch.

## Wacom Center opens but says the driver is not responding

The driver stack is running but its Mach services are not registered. Check:

```
launchctl print gui/$(id -u) | grep -i wacom
```

Wacom Center needs `com.wacom.WacomTabletDriverMessageServer`. If it is missing,
restart the agents in the correct order:

```
sudo launchctl bootout gui/$(id -u)/com.wacom.wacomtablet
sudo launchctl bootout gui/$(id -u)/Wacom_IOManager
sudo launchctl bootout gui/$(id -u)/com.wacom.DataStoreMgr

sudo launchctl bootstrap gui/$(id -u) /Library/LaunchAgents/com.wacom.DataStoreMgr.plist
sleep 2
sudo launchctl bootstrap gui/$(id -u) /Library/LaunchAgents/com.wacom.IOManager.plist
sleep 2
sudo launchctl bootstrap gui/$(id -u) /Library/LaunchAgents/com.wacom.wacomtablet.plist
```

If the endpoint appears and then disappears, the driver registered it and then
exited. Go back to the restart-loop section above.

## WacomTouchDriver is not running

Normal on a pen-only tablet. The Intuos S (CTL-4100) has no touch surface, so
the touch driver exits after finding nothing to service. It is a clean exit, not
a failure. Ignore it unless your tablet actually supports touch.

## patch.sh says the version guard was not found

The driver build is not one this patch recognises. It looks for the instruction
sequence in both the arm64 and x86_64 slices and needs exactly one match in
each.

Check your version:

```
pkgutil --pkg-info com.wacom.TabletInstaller
defaults read "/Applications/Wacom Tablet.localized/Wacom Center.app/Contents/Info.plist" CFBundleShortVersionString
```

Known working: 6.4.13-4. If Wacom changed the check in a newer build, the offset
needs finding again. Open an issue with the version number.

## Everything looks correct and the pen still does nothing

Pen input reaches macOS through `Wacom_IOManager`, which needs two permissions:

```
kTCCServiceAccessibility  com.wacom.IOManager
kTCCServicePostEvent      com.wacom.IOManager
```

`PostEvent` is what lets it synthesise cursor movement. It is granted alongside
Accessibility and does not have its own pane, but check that both rows exist:

```
sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" \
  "select service from access where client='com.wacom.IOManager' and auth_value=2;"
```

Two rows is correct. One or zero means the grant did not take; remove the entry
and add it again.

## Starting over

When the state is too confused to reason about, remove everything and reinstall.
The full list of paths is in the README under "Already tried another patch".
Partial uninstalls are what produce the strangest symptoms, because helpers in
`/Library/PrivilegedHelperTools` keep running after the application is gone.
