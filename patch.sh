#!/bin/bash
#
# patch.sh - Make the Wacom 6.4.x driver work on macOS 27.
#
# The driver refuses to initialise on macOS 27 because of a hardcoded version
# guard. This script rewrites the guard, re-signs the binaries, and fixes the
# library-validation problem that re-signing introduces.
#
# Usage:  sudo bash patch.sh
#
# Everything it changes is backed up. See restore.sh to undo.

set -u

# Apple's codesign, by absolute path. Never call `codesign` unqualified: conda,
# Homebrew and several cross-compilation toolchains ship a `codesign` of their
# own that shadows Apple's in PATH and does not understand these arguments.
# When that happens the re-signing step fails, the binaries keep their old
# Wacom signature over modified code, and macOS kills them on launch.
CS=/usr/bin/codesign

WACOM_APPS="/Applications/Wacom Tablet.localized"
TABLET_DIR="${WACOM_APPS}/.Tablet"
HELPER_DIR="/Library/PrivilegedHelperTools"

STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/Library/Application Support/Tablet/macos27-patch-backup-${STAMP}"

# bundle path | code-signing identifier
TARGETS=(
  "${WACOM_APPS}/Wacom Center.app|com.wacom.WacomCenter"
  "${TABLET_DIR}/TabletDriver.app|com.wacom.TabletDriver"
  "${TABLET_DIR}/WacomTabletDriver.app|com.wacom.wacomtablet"
  "${TABLET_DIR}/WacomTouchDriver.app|com.wacom.WacomTouchDriver"
  "${HELPER_DIR}/Wacom_IOManager.app|com.wacom.IOManager"
)

# LaunchAgents, in the order they must be started.
AGENTS=(
  /Library/LaunchAgents/com.wacom.DataStoreMgr.plist
  /Library/LaunchAgents/com.wacom.IOManager.plist
  /Library/LaunchAgents/com.wacom.wacomtablet.plist
)

FAILED=0

# ---------------------------------------------------------------- preflight

if [ "$(id -u)" -ne 0 ]; then
  echo "This script modifies files in /Applications and /Library." >&2
  echo "Run it with sudo:  sudo bash patch.sh" >&2
  exit 1
fi

# The GUI user, not root. launchctl needs the real console user's UID.
CONSOLE_USER="${SUDO_USER:-$(stat -f %Su /dev/console)}"
if [ -z "$CONSOLE_USER" ] || [ "$CONSOLE_USER" = "root" ]; then
  echo "Could not determine the logged-in user." >&2
  exit 1
fi
CONSOLE_UID="$(id -u "$CONSOLE_USER")"
GUI="gui/${CONSOLE_UID}"

OS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"

echo "macOS            $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
echo "User             ${CONSOLE_USER} (uid ${CONSOLE_UID})"
echo "codesign         ${CS}"
echo "Backup           ${BACKUP_DIR}"
echo

if [ ! -d "$WACOM_APPS" ]; then
  echo "Wacom driver not found at ${WACOM_APPS}" >&2
  echo "Install the official driver first, then run this script." >&2
  exit 1
fi

for entry in "${TARGETS[@]}"; do
  bundle="${entry%%|*}"
  if [ ! -d "$bundle" ]; then
    echo "Missing: ${bundle}" >&2
    echo "The install looks incomplete. Reinstall the driver and try again." >&2
    exit 1
  fi
done

mkdir -p "$BACKUP_DIR"

# ------------------------------------------------------------------ step 1

echo "1. Stopping Wacom services"
for label in com.wacom.wacomtablet Wacom_IOManager com.wacom.DataStoreMgr; do
  launchctl bootout "${GUI}/${label}" 2>/dev/null
done
for proc in "Wacom Center" TabletDriver WacomTabletDriver WacomTouchDriver Wacom_IOManager; do
  pkill -x "$proc" 2>/dev/null
done
sleep 2
echo "   done"
echo

# ------------------------------------------------------------------ step 2

echo "2. Patching and re-signing"
for entry in "${TARGETS[@]}"; do
  bundle="${entry%%|*}"
  ident="${entry##*|}"
  name="$(basename "$bundle" .app)"
  binary="${bundle}/Contents/MacOS/$(basename "$bundle" .app)"

  echo "   ${name}"

  if [ ! -f "$binary" ]; then
    echo "      error: executable not found"
    FAILED=1
    continue
  fi

  # Save the original entitlements before touching anything. They are needed
  # for re-signing, and they are the only copy if this goes wrong.
  ent_orig="${BACKUP_DIR}/${name}.entitlements.plist"
  "$CS" -d --entitlements :- "$bundle" 2>/dev/null > "$ent_orig"
  if [ ! -s "$ent_orig" ]; then
    rm -f "$ent_orig"
    echo "      error: could not read entitlements"
    FAILED=1
    continue
  fi

  cp -p "$binary" "${BACKUP_DIR}/$(basename "$binary").bin"

  # Rewrite the version guard.
  python3 - "$binary" "$OS_MAJOR" <<'PYTHON'
import struct
import sys

path, target = sys.argv[1], int(sys.argv[2])
data = bytearray(open(path, "rb").read())


def arm(major):
    # MOVZ W0,#1 / MOVZ W1,#major / MOVZ W2,#10 / MOVZ W3,#0
    return struct.pack(
        "<IIII",
        0x52800020,
        0x52800001 | (major << 5),
        0x52800142,
        0x52800003,
    )


def x86(major):
    # mov edi,1 / mov esi,major / mov edx,10 / xor ecx,ecx
    return (
        b"\xbf\x01\x00\x00\x00"
        + b"\xbe" + struct.pack("<I", major)
        + b"\xba\x0a\x00\x00\x00"
        + b"\x31\xc9"
    )


want_arm, want_x86 = arm(target), x86(target)

if data.count(want_arm) and data.count(want_x86):
    print(f"      already patched (guard = {target}.10)")
    raise SystemExit(0)

# The stock driver ships 26. Accept any plausible value so the script also
# works on a driver that was patched for an earlier macOS release.
found = None
for major in range(15, 50):
    if data.count(arm(major)) == 1 and data.count(x86(major)) == 1:
        found = major
        break

if found is None:
    print("      error: version guard not found - unsupported driver build")
    raise SystemExit(1)

data = bytearray(bytes(data).replace(arm(found), want_arm, 1))
data = bytearray(bytes(data).replace(x86(found), want_x86, 1))
open(path, "wb").write(bytes(data))
print(f"      patched (guard {found}.10 -> {target}.10)")
PYTHON

  if [ $? -ne 0 ]; then
    FAILED=1
    continue
  fi

  # Editing the binary invalidates Wacom's signature, so it has to be re-signed.
  # An ad-hoc signature has no Team ID, and a hardened-runtime process cannot
  # load a library signed by a different team. WacomMultiTouch.framework is
  # still signed by Wacom, so without disable-library-validation the tablet and
  # touch drivers start and immediately exit.
  #
  # The entitlement is MERGED into the originals. Replacing them outright drops
  # the sandbox configuration, the app groups and the mach-lookup exceptions,
  # and the driver stops talking to Wacom Center.
  ent_new="${BACKUP_DIR}/${name}.entitlements.patched.plist"
  python3 - "$ent_orig" "$ent_new" <<'PYTHON'
import plistlib
import sys

src, dst = sys.argv[1], sys.argv[2]
with open(src, "rb") as fh:
    ent = plistlib.load(fh)
ent["com.apple.security.cs.disable-library-validation"] = True
with open(dst, "wb") as fh:
    plistlib.dump(ent, fh)
print(f"      entitlements: {len(ent) - 1} preserved, 1 added")
PYTHON

  if [ ! -s "$ent_new" ]; then
    echo "      error: could not build entitlements"
    FAILED=1
    continue
  fi

  if ! out="$("$CS" --force --deep --sign - --options runtime \
                    --identifier "$ident" --entitlements "$ent_new" \
                    "$bundle" 2>&1)"; then
    echo "      error: signing failed - ${out}"
    FAILED=1
    continue
  fi

  if ! out="$("$CS" --verify --strict "$bundle" 2>&1)"; then
    echo "      error: signature invalid after signing - ${out}"
    FAILED=1
    continue
  fi

  echo "      re-signed, signature valid"
done
echo

# ------------------------------------------------------------------ step 3

# Start order matters. WacomTabletDriver registers its Mach services against
# the IOManager endpoint; if it starts first, the endpoints never appear and
# Wacom Center reports "the tablet driver is not responding".
echo "3. Restarting Wacom services"
for plist in "${AGENTS[@]}"; do
  if [ ! -f "$plist" ]; then
    echo "   missing: ${plist}"
    continue
  fi
  label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$plist" 2>/dev/null)"
  launchctl bootout "${GUI}/${label}" 2>/dev/null
  launchctl bootstrap "$GUI" "$plist" 2>/dev/null
  echo "   started ${label}"
  sleep 2
done
sleep 3
echo

# ------------------------------------------------------------------ step 4

echo "4. Verifying"
for entry in "${TARGETS[@]}"; do
  bundle="${entry%%|*}"
  name="$(basename "$bundle" .app)"
  binary="${bundle}/Contents/MacOS/${name}"

  printf "   %-20s " "$name"

  if "$CS" --verify --strict "$bundle" >/dev/null 2>&1; then
    printf "signature ok   "
  else
    printf "SIGNATURE BAD  "
    FAILED=1
  fi

  if "$CS" -d --entitlements :- "$bundle" 2>/dev/null \
       | grep -q disable-library-validation; then
    printf "libval ok   "
  else
    printf "LIBVAL MISSING  "
    FAILED=1
  fi

  python3 - "$binary" "$OS_MAJOR" <<'PYTHON'
import struct
import sys

data = open(sys.argv[1], "rb").read()
major = int(sys.argv[2])
want = struct.pack(
    "<IIII", 0x52800020, 0x52800001 | (major << 5), 0x52800142, 0x52800003
)
print("patched" if data.count(want) else "NOT PATCHED")
PYTHON
done
echo

echo "   Running processes:"
ps ax -o pid,comm | grep -iE "wacom|tabletdriver" | grep -v grep | sed 's/^/     /'
echo

if [ "$FAILED" -ne 0 ]; then
  echo "Something failed. Read the errors above."
  echo "To undo:  sudo bash restore.sh \"${BACKUP_DIR}\""
  exit 1
fi

cat <<EOF
Patch applied.

One step is left, and it cannot be scripted. Re-signing removes the Team ID
from the driver, so macOS treats these as different applications and discards
the Accessibility permission they had. Without it WacomTabletDriver exits a
second or two after starting, over and over, and Wacom Center reports that the
driver is not responding.

Grant it by hand:

  1. Open System Settings, then Privacy & Security, then Accessibility.
  2. Remove any existing Wacom entries with the minus button. They refer to
     the old signature and will never match again.
  3. Add these, either by dragging them from Finder or with the plus button
     and Cmd+Shift+G to type the path:

       ${TABLET_DIR}/WacomTabletDriver.app
       ${TABLET_DIR}/TabletDriver.app
       ${HELPER_DIR}/Wacom_IOManager.app

  4. Turn each one on. Gatekeeper will warn about an unidentified developer
     and may show the name as "(null)". That is expected for an ad-hoc
     signature. Choose Open Anyway.
  5. Repeat in Privacy & Security, then Input Monitoring.

Then open Wacom Center.

Backup of the original binaries and entitlements:
  ${BACKUP_DIR}
EOF
