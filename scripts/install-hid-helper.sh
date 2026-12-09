#!/usr/bin/env bash
#
# Installs the fast-touch helper for Device Mirroring (devicemirroring-hid).
#
#   scripts/install-hid-helper.sh
#
# Creates a Python virtual environment in "~/Library/Application Support/Device Mirroring/hid" with pymobiledevice3
# (pinned) and copies the helper there. The Mac app starts it per device and sends touches through iOS's CoreDevice
# HID service: about 30 ms per tap instead of about 1.3 s through the Agent Bridge.
#
# Needs Python 3.9 or later (Homebrew's python3 works) and, on each iPhone or iPad: iOS/iPadOS 27, Developer Mode on,
# and the device paired with this Mac (connect it once with a cable and trust the Mac, or use Xcode's Devices window).
#
# pymobiledevice3 is GPL-3.0 and runs as a separate program; see NOTICE.

set -euo pipefail

PMD3_VERSION="11.72.1"
DEST="$HOME/Library/Application Support/Device Mirroring/hid"
HERE="$(cd "$(dirname "$0")" && pwd)"

# The helper sits next to this script in the app bundle, or in ../helper in the repository.
HELPER="$HERE/devicemirroring-hid.py"
[[ -f "$HELPER" ]] || HELPER="$HERE/../helper/devicemirroring-hid.py"
[[ -f "$HELPER" ]] || { echo "error: devicemirroring-hid.py not found next to this script or in ../helper" >&2; exit 1; }

PY=""
for candidate in /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3.12 /opt/homebrew/bin/python3 /usr/local/bin/python3 python3.13 python3.12 python3.11 python3; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
    PY="$(command -v "$candidate")"
    break
  fi
done
[[ -n "$PY" ]] || { echo "error: Python 3.9 or later is needed. Install it with: brew install python" >&2; exit 1; }

echo "==> Using $PY ($("$PY" --version 2>&1))"
mkdir -p "$DEST"
if [[ ! -x "$DEST/venv/bin/python3" ]]; then
  echo "==> Creating the virtual environment"
  "$PY" -m venv "$DEST/venv"
fi
echo "==> Installing pymobiledevice3 $PMD3_VERSION"
"$DEST/venv/bin/python3" -m pip install --quiet --upgrade pip
"$DEST/venv/bin/python3" -m pip install --quiet "pymobiledevice3==$PMD3_VERSION"
cp "$HELPER" "$DEST/devicemirroring-hid.py"
chmod +x "$DEST/devicemirroring-hid.py"
"$DEST/venv/bin/python3" -c 'import pymobiledevice3.remote.core_device.hid_service, pymobiledevice3.remote.native_tunnel' \
  || { echo "error: pymobiledevice3 did not install correctly" >&2; exit 1; }
echo "==> Installed in $DEST"
echo "    Device Mirroring uses it the next time a device connects (or click Retry in Settings, Control)."
