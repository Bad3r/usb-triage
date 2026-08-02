#!/usr/bin/env bash
# Read-only triage for a USB mass-storage device that misbehaves or reports no
# capacity. Performs no writes to the media. Attempts a SCSI rescan and a USB
# port reset, both of which recover a device that lost its medium to a transient
# fault rather than a controller failure.
#
# usage: sudo ./01-diagnose.sh [/dev/sdX | vid:pid]
#        with no argument, auto-selects the only removable USB device present
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

need_root
resolve_target "${1:-}"

hdr "0. Target identification"
if [ -n "${TARGET_DEV:-}" ]; then
  info "block device: $TARGET_DEV"
  lsblk -o NAME,SIZE,TYPE,TRAN,RM,MODEL,SERIAL "$TARGET_DEV" 2>&1
  assert_usb_removable "$TARGET_DEV" \
    || die "target failed the USB/removable interlock"
else
  warn "device enumerates on USB but exposes no block node"
fi
info "usb sysfs:    ${TARGET_USB:-unknown}"
info "usb id:       ${TARGET_VIDPID:-unknown}"
[ -n "${TARGET_USB:-}" ] && [ -e "$TARGET_USB/manufacturer" ] \
  && info "manufacturer: $(cat "$TARGET_USB/manufacturer")"
[ -n "${TARGET_USB:-}" ] && [ -e "$TARGET_USB/product" ] \
  && info "product:      $(cat "$TARGET_USB/product")"
[ -n "${TARGET_USB:-}" ] && [ -e "$TARGET_USB/serial" ] \
  && info "serial:       $(cat "$TARGET_USB/serial")"
# Absent manufacturer/product/serial is a counterfeit signal: branded retail
# drives populate all three string descriptors.

if [ -n "${TARGET_DEV:-}" ]; then
  hdr "1. Current reported capacity"
  printf 'sysfs size (512b sectors): '; cat "/sys/block/$TARGET_BASE/size"
  blockdev --getsize64 "$TARGET_DEV" 2>&1 || true

  hdr "2. Force SCSI rescan"
  echo 1 > "/sys/block/$TARGET_BASE/device/rescan"
  sleep 2
  printf 'sysfs size after rescan: '; cat "/sys/block/$TARGET_BASE/size"

  hdr "3. SCSI INQUIRY / READ CAPACITY"
  tool sg3_utils sg_inq "$TARGET_DEV" 2>&1 | head -20
  tool sg3_utils sg_readcap -l "$TARGET_DEV" 2>&1 | head -10
fi

hdr "4. USB port reset (re-enumerate the device)"
# A condition that survives re-enumeration originates in the device controller,
# not the host port. This is the cheapest way to tell those two apart.
if [ -n "${TARGET_USB:-}" ] && [ -w "$TARGET_USB/authorized" ]; then
  echo 0 > "$TARGET_USB/authorized"; sleep 2
  echo 1 > "$TARGET_USB/authorized"; sleep 4
  udevadm settle 2>/dev/null || true
  info "port reset done on $(basename "$TARGET_USB")"
else
  info "SKIP: ${TARGET_USB:-<no usb path>}/authorized not writable"
fi

hdr "5. Capacity after reset"
for d in /sys/block/sd*; do
  [ -e "$d" ] || continue
  printf '%s size(512b sectors): ' "$(basename "$d")"; cat "$d/size"
done
lsblk -o NAME,SIZE,TYPE,TRAN,RM,MODEL,FSTYPE 2>&1 | grep -E 'NAME|sd'

hdr "6. Recent kernel messages"
PAT='usb-storage|scsi'
[ -n "${TARGET_BASE:-}" ] && PAT="$PAT|${TARGET_BASE}"
[ -n "${TARGET_USB:-}" ] && PAT="$PAT|$(basename "$TARGET_USB")"
dmesg | grep -iE "$PAT" | tail -30
