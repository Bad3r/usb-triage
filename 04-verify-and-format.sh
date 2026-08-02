#!/usr/bin/env bash
# DESTRUCTIVE. Proves real capacity, wipes, then builds a clean volume.
#
# Order matters: capacity is proven BEFORE the filesystem is built, because
# formatting a drive that lies about its size produces a volume that silently
# discards everything written past the real end of flash. Testing afterwards
# means discovering the lie with data already on it.
#
# Deliberately single-pass. On flash, wear leveling and the FTL mean the
# controller chooses which physical cells receive writes, so repeated passes
# cannot guarantee coverage of every cell and only consume write cycles. One
# pass destroys the filesystem and any file-resident malware; that is the entire
# benefit available at this layer. It does not touch controller firmware.
#
# usage: sudo ./04-verify-and-format.sh <target> [options]
#   <target>         /dev/disk/by-id/usb-... (preferred), /dev/sdX, or vid:pid.
#                    A by-id path still names the same hardware after a replug;
#                    sdX does not survive re-enumeration.
#   --label NAME     volume label (default USB)
#   --fs FS          exfat | ntfs | vfat | ext4   (default exfat)
#   --scheme SCHEME  mbr | gpt                    (default mbr)
#   --skip-probe     skip the f3probe capacity test. Only for a drive whose
#                    real capacity you have already proven.
#   --skip-fill      skip the end-to-end f3write/f3read pass after formatting.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

DEV=""; LABEL="USB"; FS="exfat"; SCHEME="mbr"; SKIP_PROBE=0; SKIP_FILL=0

while [ $# -gt 0 ]; do
  case "$1" in
    --label)  LABEL="${2:-}"; shift 2 ;;
    --fs)     FS="${2:-}"; shift 2 ;;
    --scheme) SCHEME="${2:-}"; shift 2 ;;
    --skip-probe) SKIP_PROBE=1; shift ;;
    --skip-fill)  SKIP_FILL=1; shift ;;
    -h|--help) sed -n '/^# usage:/,/^set -/p' "$0" | sed 's/^# \{0,1\}//;$d'; exit 0 ;;
    -*) die "unknown argument: $1" ;;
    *)  [ -z "$DEV" ] || die "unexpected argument: $1"; DEV="$1"; shift ;;
  esac
done

need_root
[ -n "$DEV" ] || die "usage: $0 <by-id path|/dev/sdX> [--label NAME] [--fs exfat|ntfs|vfat|ext4] [--scheme mbr|gpt]"

case "$FS" in exfat|ntfs|vfat|ext4) ;; *) die "--fs must be exfat, ntfs, vfat or ext4" ;; esac
case "$SCHEME" in mbr|gpt) ;; *) die "--scheme must be mbr or gpt" ;; esac
if [ "$FS" = "vfat" ] && [ "${#LABEL}" -gt 11 ]; then
  die "vfat labels are limited to 11 characters (got ${#LABEL}: $LABEL)"
fi

GIVEN="$DEV"
resolve_target "$DEV"
DEV="$TARGET_DEV"

hdr "1. Safety interlocks"
assert_whole_disk "$DEV"
assert_usb_removable "$DEV"
assert_not_system_disk "$DEV"

if lsblk -no MOUNTPOINTS "$DEV" | grep -q .; then
  info "Mounted partitions found; unmounting:"
  lsblk -no PATH,MOUNTPOINTS "$DEV" | grep . || true
  umount -R "${DEV}"?* 2>/dev/null || true
fi
lsblk -no MOUNTPOINTS "$DEV" | grep -q . && die "still mounted, refusing"

SIZE_B="$(blockdev --getsize64 "$DEV")"
[ "$SIZE_B" -gt 0 ] || die "$DEV reports zero capacity; nothing to format. Run 01-diagnose.sh and 02-sense.sh first."

# The kernel name is what the interlocks act on, but it is the least stable
# identifier the operator can check: a re-enumeration reorders sdX. The gate
# below shows the persistent identity so the confirmation is made against
# something that still names the same hardware after a replug.
echo
info "requested:  $GIVEN"
info "kernel:     $DEV"
info "by-id:      ${TARGET_BYID:-<none: device exposes no stable identifier>}"
info "usb id:     ${TARGET_VIDPID:-unknown}"
info "size:       $SIZE_B bytes ($((SIZE_B / 1024 / 1024)) MiB)"
info "target fs:  $FS on $SCHEME"
[ -n "${TARGET_BYID:-}" ] || warn "no by-id link. Counterfeit drives frequently omit the serial descriptor; re-verify the kernel name has not moved since you looked."
lsblk -o NAME,SIZE,TYPE,TRAN,RM,MODEL,SERIAL "$DEV"

echo
confirm_word ERASE "Type ERASE to wipe the device above irreversibly: "

if [ "$SKIP_PROBE" -eq 0 ]; then
  hdr "2. Real-capacity test (detects counterfeit/fake-size flash)"
  info "This writes to the device and takes a while on slow sticks."
  tool f3 f3probe --destructive --time-ops "$DEV" \
    || die "f3probe failed. Do not trust this drive."

  echo
  echo ">>> If f3probe reported anything other than 'Good news: The device is good',"
  echo ">>> stop now. A fake-capacity drive cannot be made safe by formatting."
  confirm_word GOOD "Type GOOD to continue, anything else aborts: "
else
  warn "capacity probe skipped by request; fake-capacity flash will not be detected"
fi

hdr "3. Single-pass wipe"
if blkdiscard -f "$DEV" 2>/dev/null; then
  info "blkdiscard succeeded (controller-level discard)"
else
  info "blkdiscard unsupported; falling back to one urandom pass"
  dd if=/dev/urandom of="$DEV" bs=4M status=progress conv=fsync || true
fi
wipefs -a "$DEV"
partprobe "$DEV" 2>/dev/null || true

hdr "4. Partition table ($SCHEME)"
# MBR is the broadly compatible choice for a removable volume (older Windows,
# car head units, TVs, BIOS-only machines). GPT only pays off on modern hosts.
case "$SCHEME:$FS" in
  mbr:vfat) PTYPE="0c" ;;
  mbr:ext4) PTYPE="83" ;;
  mbr:*)    PTYPE="07" ;;
  gpt:ext4) PTYPE="0FC63DAF-8483-4772-8E79-3D69D8477DE4" ;;
  gpt:*)    PTYPE="EBD0A0A2-B9E5-4433-87C0-68B6B72699C7" ;;
esac
[ "$SCHEME" = "mbr" ] && LABELTYPE="dos" || LABELTYPE="gpt"

sfdisk "$DEV" <<EOF
label: $LABELTYPE
start=2048, type=$PTYPE
EOF

partprobe "$DEV" 2>/dev/null || true
udevadm settle
PART="$(lsblk -nlo PATH,TYPE "$DEV" | awk '$2=="part"{print $1; exit}')"
[ -n "$PART" ] && [ -b "$PART" ] || die "partition device not found after partitioning"
info "partition: $PART"

hdr "5. Filesystem ($FS)"
case "$FS" in
  exfat) tool exfatprogs mkfs.exfat -L "$LABEL" "$PART" ;;
  ntfs)  tool ntfs3g mkntfs --quick --label "$LABEL" "$PART" ;;
  vfat)  tool dosfstools mkfs.vfat -F 32 -n "$LABEL" "$PART" ;;
  ext4)  tool e2fsprogs mkfs.ext4 -L "$LABEL" "$PART" ;;
esac

hdr "6. End-to-end write/read verification"
if [ "$SKIP_FILL" -eq 1 ]; then
  warn "fill verification skipped by request"
else
  MNT="$(mktemp -d)"
  cleanup() {
    mountpoint -q "$MNT" && umount "$MNT"
    rmdir "$MNT" 2>/dev/null || true
  }
  trap cleanup EXIT
  if [ "$FS" = "ntfs" ]; then
    mount -t ntfs3 "$PART" "$MNT" 2>/dev/null || mount "$PART" "$MNT"
  else
    mount "$PART" "$MNT"
  fi
  tool_shell f3 f3write "f3write '$MNT' && f3read '$MNT'"
  rm -f "$MNT"/*.h2w
  cleanup
  trap - EXIT
fi

hdr "Done"
lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID "$DEV"
echo
echo "This verifies the storage layer only. It cannot attest to controller"
echo "firmware. If this drive has ever been through a vendor reflash tool,"
echo "keep the udev interface restriction installed (see 05-gen-udev-rule.sh)"
echo "and do not use it for anything sensitive."
