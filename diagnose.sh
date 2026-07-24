#!/bin/bash
#
# diagnose.sh - Report the state of the Wacom driver. Changes nothing.
#
# Usage:  bash diagnose.sh
#
# Run this before opening an issue and paste the output.

CS=/usr/bin/codesign
WACOM_APPS="/Applications/Wacom Tablet.localized"
TABLET_DIR="${WACOM_APPS}/.Tablet"
HELPER_DIR="/Library/PrivilegedHelperTools"
TCC_DB="/Library/Application Support/com.apple.TCC/TCC.db"

TARGETS=(
  "${WACOM_APPS}/Wacom Center.app"
  "${TABLET_DIR}/TabletDriver.app"
  "${TABLET_DIR}/WacomTabletDriver.app"
  "${TABLET_DIR}/WacomTouchDriver.app"
  "${HELPER_DIR}/Wacom_IOManager.app"
)

rule() { printf '%s\n' "----------------------------------------------------------------"; }

rule
echo "SYSTEM"
rule
echo "macOS        $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "Hardware     $(uname -m)"
echo "SIP          $(csrutil status 2>/dev/null | sed 's/System Integrity Protection status: //')"
echo

rule
echo "CODESIGN IN PATH"
rule
# A shadowed codesign is the single most common reason the patch appears to
# work and does not. Check it first.
which_cs="$(command -v codesign 2>/dev/null)"
echo "codesign resolves to: ${which_cs:-not found}"
if [ -n "$which_cs" ] && [ "$which_cs" != "$CS" ]; then
  echo
  echo "WARNING: this is not Apple's codesign."
  echo "Anything that calls codesign without a full path will use the wrong one."
  echo "This repo's scripts always use ${CS}, so they are unaffected, but other"
  echo "tools on this machine are not. Consider renaming or removing it."
fi
echo

rule
echo "DRIVER INSTALL"
rule
if [ -d "$WACOM_APPS" ]; then
  echo "Location     ${WACOM_APPS}"
else
  echo "Location     NOT INSTALLED"
fi
receipt="$(pkgutil --pkgs 2>/dev/null | grep -i wacom | head -1)"
if [ -n "$receipt" ]; then
  echo "Receipt      ${receipt}"
  epoch="$(pkgutil --pkg-info "$receipt" 2>/dev/null | awk -F': ' '/^install-time/{print $2}')"
  [ -n "$epoch" ] && echo "Installed    $(date -r "$epoch" '+%Y-%m-%d %H:%M:%S')"
else
  echo "Receipt      none found"
fi
# The bundle version is more useful than the receipt version, which is often 0.
info="${WACOM_APPS}/Wacom Center.app/Contents/Info.plist"
if [ -f "$info" ]; then
  echo "Version      $(defaults read "$info" CFBundleShortVersionString 2>/dev/null) (build $(defaults read "$info" CFBundleVersion 2>/dev/null))"
fi
echo

rule
echo "BINARIES"
rule
printf "%-22s %-12s %-10s %s\n" "COMPONENT" "SIGNATURE" "LIBVAL" "VERSION GUARD"
for bundle in "${TARGETS[@]}"; do
  name="$(basename "$bundle" .app)"
  binary="${bundle}/Contents/MacOS/${name}"

  if [ ! -d "$bundle" ]; then
    printf "%-22s %-12s %-10s %s\n" "$name" "MISSING" "-" "-"
    continue
  fi

  if "$CS" --verify --strict "$bundle" >/dev/null 2>&1; then
    sig="valid"
  else
    sig="INVALID"
  fi

  if "$CS" -d --entitlements :- "$bundle" 2>/dev/null | grep -q disable-library-validation; then
    lv="yes"
  else
    lv="no"
  fi

  guard="unknown"
  if [ -f "$binary" ]; then
    guard="$(python3 - "$binary" <<'PYTHON'
import struct
import sys

data = open(sys.argv[1], "rb").read()
for major in range(15, 50):
    pat = struct.pack(
        "<IIII", 0x52800020, 0x52800001 | (major << 5), 0x52800142, 0x52800003
    )
    if data.count(pat):
        print(f"{major}.10")
        break
else:
    print("not found")
PYTHON
)"
  fi

  printf "%-22s %-12s %-10s %s\n" "$name" "$sig" "$lv" "$guard"
done
echo
echo "A signature of INVALID means the binary was edited and not re-signed."
echo "macOS kills those with 'SIGKILL (Code Signature Invalid)'."
echo

rule
echo "PROCESSES"
rule
if ps ax -o pid,comm | grep -iE "wacom|tabletdriver" | grep -qv grep; then
  ps ax -o pid,comm | grep -iE "wacom|tabletdriver" | grep -v grep
else
  echo "none running"
fi
echo

rule
echo "RESTART LOOP CHECK"
rule
echo "Sampling WacomTabletDriver for 10 seconds."
prev=""; changes=0; seen=0; absent=0
for _ in 1 2 3 4 5; do
  cur="$(pgrep -x WacomTabletDriver | head -1)"
  if [ -n "$cur" ]; then
    seen=$((seen + 1))
    [ -n "$prev" ] && [ "$cur" != "$prev" ] && changes=$((changes + 1))
  else
    absent=$((absent + 1))
  fi
  prev="$cur"
  sleep 2
done

if [ "$seen" -eq 0 ]; then
  echo "WacomTabletDriver is not running at all."
  echo "Either the driver stack is stopped, or it exits too fast to catch."
  echo "Start it with:  sudo launchctl kickstart -k gui/\$(id -u)/com.wacom.wacomtablet"
elif [ "$changes" -ge 2 ] || [ "$absent" -ge 2 ]; then
  echo "PID changed ${changes} times, missing on ${absent} of 5 samples."
  echo "The driver is restarting in a loop."
  echo "This is almost always a missing Accessibility permission."
else
  echo "PID stable."
fi
echo

rule
echo "MACH SERVICES"
rule
uid="$(id -u)"
found="$(launchctl print "gui/${uid}" 2>/dev/null \
         | grep -E "^[[:space:]]+0x[0-9a-f]+[[:space:]]+[MU][[:space:]]+[AD][[:space:]]" \
         | grep -i wacom)"
if [ -n "$found" ]; then
  echo "$found" | awk '{print "  " $4}'
else
  echo "  none registered"
fi
echo
echo "Wacom Center needs com.wacom.WacomTabletDriverMessageServer."
echo "If it is absent, Wacom Center reports that the driver is not responding."
echo

rule
echo "PERMISSIONS"
rule
if [ -r "$TCC_DB" ]; then
  rows="$(sqlite3 "$TCC_DB" \
          "select service || '  ' || client from access where client like '%acom%' and auth_value=2;" \
          2>/dev/null)"
  if [ -n "$rows" ]; then
    echo "$rows" | sed 's/^/  granted: /'
  else
    echo "  no Wacom permissions granted"
  fi
  echo
  echo "  Needed:"
  echo "    kTCCServiceAccessibility  com.wacom.wacomtablet   (WacomTabletDriver)"
  echo "    kTCCServiceAccessibility  com.wacom.IOManager     (Wacom_IOManager)"
else
  echo "  Cannot read the TCC database."
  echo "  Give your terminal Full Disk Access to see permissions here, or just"
  echo "  check System Settings > Privacy & Security > Accessibility."
fi
echo

rule
echo "TABLET"
rule
if ioreg -p IOUSB -l -w0 2>/dev/null | grep -q '"idVendor" = 1386'; then
  echo "  connected over USB"
  ioreg -c IOHIDDevice -r -d1 2>/dev/null \
    | awk '/VendorID" = 1386/,/^$/' \
    | grep '"Product"' | sed 's/^ */  /'
else
  echo "  NOT DETECTED"
  echo "  No device with Wacom's USB vendor ID (0x056a) is attached."
  echo "  Check the cable and the port before debugging anything else."
fi
echo

rule
echo "RECENT CRASHES"
rule
n="$(find ~/Library/Logs/DiagnosticReports -maxdepth 1 \
     \( -iname "*acom*" -o -iname "*Tablet*" \) -newermt "-1 hour" 2>/dev/null | wc -l | tr -d ' ')"
echo "  ${n} in the last hour"
if [ "$n" -gt 0 ]; then
  latest="$(find ~/Library/Logs/DiagnosticReports -maxdepth 1 \
            \( -iname "*acom*" -o -iname "*Tablet*" \) -newermt "-1 hour" 2>/dev/null \
            | head -1)"
  echo "  most recent: $(basename "$latest")"
  python3 - "$latest" <<'PYTHON' 2>/dev/null
import json
import sys

raw = open(sys.argv[1]).read()
_, body = raw.split("\n", 1)
report = json.loads(body)
exc = report.get("exception", {})
term = report.get("termination", {})
if exc:
    print(f"    signal:      {exc.get('signal')}")
    print(f"    type:        {exc.get('type')}")
if term:
    print(f"    namespace:   {term.get('namespace')}")
    print(f"    indicator:   {term.get('indicator')}")
PYTHON
  echo
  echo "  A CODESIGNING namespace with an 'Invalid Page' indicator means the"
  echo "  binary was modified without being re-signed. Run patch.sh."
fi
echo
