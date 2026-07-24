#!/bin/bash
#
# restore.sh - Undo patch.sh by putting the original binaries back.
#
# Usage:  sudo bash restore.sh [backup-directory]
#
# With no argument it uses the most recent backup. Backups live in
# /Library/Application Support/Tablet/macos27-patch-backup-<timestamp>.
#
# Restoring returns the driver to a clean, Wacom-signed state. The version-check
# bug comes back with it, so the tablet will stop working again. This is for
# getting back to a known-good starting point, usually before reinstalling.

set -u

CS=/usr/bin/codesign
BACKUP_ROOT="/Library/Application Support/Tablet"

WACOM_APPS="/Applications/Wacom Tablet.localized"
TABLET_DIR="${WACOM_APPS}/.Tablet"
HELPER_DIR="/Library/PrivilegedHelperTools"

# backup filename | destination binary
MAP=(
  "Wacom Center.bin|${WACOM_APPS}/Wacom Center.app/Contents/MacOS/Wacom Center"
  "TabletDriver.bin|${TABLET_DIR}/TabletDriver.app/Contents/MacOS/TabletDriver"
  "WacomTabletDriver.bin|${TABLET_DIR}/WacomTabletDriver.app/Contents/MacOS/WacomTabletDriver"
  "WacomTouchDriver.bin|${TABLET_DIR}/WacomTouchDriver.app/Contents/MacOS/WacomTouchDriver"
  "Wacom_IOManager.bin|${HELPER_DIR}/Wacom_IOManager.app/Contents/MacOS/Wacom_IOManager"
)

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo:  sudo bash restore.sh" >&2
  exit 1
fi

CONSOLE_USER="${SUDO_USER:-$(stat -f %Su /dev/console)}"
CONSOLE_UID="$(id -u "$CONSOLE_USER")"
GUI="gui/${CONSOLE_UID}"

if [ "$#" -ge 1 ]; then
  BACKUP="$1"
else
  BACKUP="$(ls -d "${BACKUP_ROOT}"/macos27-patch-backup-* 2>/dev/null | sort | tail -1)"
fi

if [ -z "${BACKUP:-}" ] || [ ! -d "$BACKUP" ]; then
  echo "No backup found." >&2
  echo "Looked in ${BACKUP_ROOT}/macos27-patch-backup-*" >&2
  echo "Pass one explicitly:  sudo bash restore.sh /path/to/backup" >&2
  exit 1
fi

echo "Restoring from ${BACKUP}"
echo

echo "1. Stopping Wacom services"
for label in com.wacom.wacomtablet Wacom_IOManager com.wacom.DataStoreMgr; do
  launchctl bootout "${GUI}/${label}" 2>/dev/null
done
for proc in "Wacom Center" TabletDriver WacomTabletDriver WacomTouchDriver Wacom_IOManager; do
  pkill -x "$proc" 2>/dev/null
done
sleep 2
echo

echo "2. Restoring binaries"
FAILED=0
for entry in "${MAP[@]}"; do
  src="${BACKUP}/${entry%%|*}"
  dst="${entry##*|}"
  name="$(basename "$dst")"

  if [ ! -f "$src" ]; then
    echo "   ${name}: not in this backup, skipped"
    continue
  fi
  if [ ! -d "$(dirname "$dst")" ]; then
    echo "   ${name}: destination is gone, skipped"
    continue
  fi

  if cp -p "$src" "$dst"; then
    echo "   ${name}: restored"
  else
    echo "   ${name}: FAILED"
    FAILED=1
  fi
done
echo

# The restored binaries carry Wacom's original signature, which is valid again
# now that the bytes match. No re-signing needed.
echo "3. Verifying signatures"
for entry in "${MAP[@]}"; do
  dst="${entry##*|}"
  bundle="$(dirname "$(dirname "$(dirname "$dst")")")"
  [ -d "$bundle" ] || continue
  printf "   %-22s " "$(basename "$bundle" .app)"
  if "$CS" --verify --strict "$bundle" >/dev/null 2>&1; then
    echo "valid"
  else
    echo "INVALID"
    FAILED=1
  fi
done
echo

echo "4. Restarting Wacom services"
for plist in /Library/LaunchAgents/com.wacom.DataStoreMgr.plist \
             /Library/LaunchAgents/com.wacom.IOManager.plist \
             /Library/LaunchAgents/com.wacom.wacomtablet.plist; do
  [ -f "$plist" ] || continue
  label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$plist" 2>/dev/null)"
  launchctl bootout "${GUI}/${label}" 2>/dev/null
  launchctl bootstrap "$GUI" "$plist" 2>/dev/null
  echo "   started ${label}"
  sleep 2
done
echo

if [ "$FAILED" -ne 0 ]; then
  echo "Some steps failed. If the driver is in a bad state, uninstall it and"
  echo "install a fresh copy from wacom.com rather than fighting it."
  exit 1
fi

echo "Original binaries restored. The macOS 27 version-check bug is back, so"
echo "the tablet will not work until you run patch.sh again."
