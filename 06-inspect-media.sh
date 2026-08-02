#!/usr/bin/env bash
# Read-only inspection of removable media of unknown provenance: what is on it,
# and what about it is worth a second look before anything gets opened.
#
# This reports. It does not clean, quarantine, or scan with signatures, and it
# never executes anything from the medium.
#
# THE MOUNT ITSELF IS THE RISK. Kernel filesystem drivers parse attacker-
# controlled metadata, and crafted images have produced memory-corruption bugs
# in ext4, ntfs, and others. Mounting untrusted media on a host you care about
# is a real, if modest, exposure. In order of safety:
#   1. --image PATH   capture a raw image, mount nothing, inspect elsewhere
#   2. inspect inside 03-isolated-vm.sh, where a driver bug costs you a VM
#   3. default        read-only host mount with nodev,nosuid,noexec
#
# usage: sudo ./06-inspect-media.sh <target> [options]
#   <target>       /dev/disk/by-id/... (preferred), /dev/sdX, or vid:pid
#   --image PATH   dd a raw image to PATH and stop; nothing is mounted
#   --list         list every file, not just the top level and the flagged set
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

DEV=""; IMAGE=""; LIST=0

while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="${2:-}"; shift 2 ;;
    --list)  LIST=1; shift ;;
    -h|--help) sed -n '/^# usage:/,/^set -/p' "$0" | sed 's/^# \{0,1\}//;$d'; exit 0 ;;
    -*) die "unknown argument: $1" ;;
    *)  [ -z "$DEV" ] || die "unexpected argument: $1"; DEV="$1"; shift ;;
  esac
done

need_root
[ -n "$DEV" ] || die "usage: $0 <by-id path|/dev/sdX|vid:pid> [--image PATH] [--list]"

resolve_target "$DEV"
DEV="$TARGET_DEV"
[ -n "$DEV" ] || die "target has no block node; nothing to inspect"
assert_whole_disk "$DEV"
assert_not_system_disk "$DEV"

TRAN="$(lsblk -ndo TRAN "$DEV" 2>/dev/null || true)"
case "$TRAN" in
  usb|mmc) ;;
  *) die "$DEV is on the '$TRAN' transport, not usb or mmc. Refusing." ;;
esac
[ "$(cat "/sys/block/$TARGET_BASE/removable" 2>/dev/null)" = "1" ] \
  || die "$DEV is not removable. Refusing."

hdr "1. Device identity"
info "kernel:  $DEV"
info "by-id:   ${TARGET_BYID:-<none: no stable identifier exposed>}"
info "usb id:  ${TARGET_VIDPID:-n/a}"
if [ -n "${TARGET_USB:-}" ]; then
  for f in manufacturer product serial; do
    [ -e "$TARGET_USB/$f" ] && info "$(printf '%-8s' "$f:")$(cat "$TARGET_USB/$f")"
  done
fi
# All three descriptors absent is a counterfeit signal; branded retail media
# populates them. See docs/threat-model.md.

hdr "2. Advertised interfaces"
# More than one interface on a storage device is the BadUSB shape: the extra
# interface is usually HID, and it acts the moment the device is plugged in.
if [ -n "${TARGET_USB:-}" ]; then
  found_iface=0
  for iface in "$TARGET_USB"/*:*; do
    [ -e "$iface/bInterfaceClass" ] || continue
    found_iface=1
    cls="$(cat "$iface/bInterfaceClass")"
    case "$cls" in
      08) note="mass storage (expected)" ;;
      03) note="HID -- a storage device should not have this" ;;
      09) note="hub" ;;
      *)  note="non-storage" ;;
    esac
    info "  $(basename "$iface")  class $cls  $note"
  done
  [ "$found_iface" -eq 1 ] || info "  none enumerated"
else
  info "  n/a (not a USB device)"
fi

hdr "3. Partition table and geometry"
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINTS "$DEV"
echo
tool util-linux sfdisk --list "$DEV" 2>&1 | head -20

if [ -n "$IMAGE" ]; then
  hdr "4. Raw image capture (nothing mounted)"
  [ -e "$IMAGE" ] && die "$IMAGE already exists; refusing to overwrite"
  info "writing $DEV to $IMAGE"
  dd if="$DEV" of="$IMAGE" bs=4M status=progress conv=fsync
  info "done. Inspect the image on a host you are willing to expose, or in a VM."
  exit 0
fi

hdr "4. Read-only inspection of each filesystem"
warn "mounting untrusted filesystems exercises kernel drivers; see the header"

MNT="$(mktemp -d)"
MOUNTED=""
cleanup() {
  [ -n "$MOUNTED" ] && mountpoint -q "$MNT" && umount "$MNT" 2>/dev/null || true
  rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

while read -r part fstype; do
  [ -n "$fstype" ] || { info "$part: no recognised filesystem, skipping"; continue; }
  echo
  info "--- $part ($fstype) ---"
  # nodev,nosuid,noexec neutralise device nodes, setuid bits, and direct
  # execution from the medium. ro keeps the inspection from changing evidence.
  if ! mount -o ro,nodev,nosuid,noexec "$part" "$MNT" 2>&1; then
    warn "could not mount $part read-only; skipping"
    continue
  fi
  MOUNTED=1

  df -h "$MNT" | tail -1
  info "files: $(find "$MNT" -type f 2>/dev/null | wc -l)  dirs: $(find "$MNT" -type d 2>/dev/null | wc -l)"

  echo
  info "top level:"
  # -q forces non-printable characters to '?'. Without it, a filename carrying
  # ANSI escapes rewrites the terminal of whoever is reading the report.
  # shellcheck disable=SC2012  # sizes and modes wanted; -q covers the escape risk
  ls -lAhq "$MNT" 2>/dev/null | head -40

  if [ "$LIST" -eq 1 ]; then
    echo
    info "full listing:"
    find "$MNT" -mindepth 1 -printf '%y %10s %p\n' 2>/dev/null | sed "s|$MNT|.|" | head -500
  fi

  echo
  info "worth a second look:"
  flagged=0
  # LC_ALL=C makes %q escape multibyte characters bytewise. In a UTF-8 locale
  # %q passes U+202E straight through, so a name flagged for carrying an
  # override would still render deceptively in this very report.
  emit() { flagged=1; printf '  %s: %s\n' "$1" "$(LC_ALL=C printf '%q' "${2#"$MNT"/}")"; }

  # scan <label> <find-expression...>
  scan() {
    local label="$1"; shift
    while IFS= read -r -d '' f; do emit "$label" "$f"; done \
      < <(find "$MNT" "$@" -print0 2>/dev/null)
  }

  scan "autorun descriptor" -maxdepth 2 \
    \( -iname 'autorun.inf' -o -iname 'desktop.ini' \)

  scan "shortcut (.lnk can carry a command line)" -iname '*.lnk'

  scan "executable/script" \
    \( -iname '*.exe' -o -iname '*.scr' -o -iname '*.com' \
    -o -iname '*.bat' -o -iname '*.cmd' -o -iname '*.pif' -o -iname '*.vbs' \
    -o -iname '*.js' -o -iname '*.jar' -o -iname '*.ps1' -o -iname '*.msi' \)

  scan "double extension" -regextype posix-extended \
    -iregex '.*\.(pdf|doc|docx|xls|xlsx|jpg|jpeg|png|txt|mp4)\.(exe|scr|com|bat|cmd|pif|vbs|js|lnk)$'

  # U+202E flips the apparent order of the rest of the name, so a file that
  # really ends in .exe can render as though it ends in .txt.
  scan "right-to-left override in name" -name '*'$'‮''*'

  scan "hidden top-level entry" -maxdepth 1 -name '.*' -not -name '.'

  [ "$flagged" -eq 0 ] && info "  nothing flagged"

  umount "$MNT"
  MOUNTED=""
done < <(lsblk -nro PATH,FSTYPE,TYPE "$DEV" | awk '$3=="part"{print $1, $2}')

cleanup
trap - EXIT

hdr "Done"
cat <<'EOF'
Flagged entries are shapes worth questioning, not verdicts. Nothing here
inspects file contents, and none of it says anything about controller
firmware: a device can pass every check above and still carry a hostile
firmware payload. See docs/threat-model.md for what each layer covers.

To reclaim the device rather than read it:  04-verify-and-format.sh
EOF
