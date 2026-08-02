#!/usr/bin/env bash
# Disposable, network-isolated Windows VM with a single USB device passed
# through. Built for running vendor mass-production / firmware tools that are
# distributed as unsigned Windows binaries from forum mirrors, but the sandbox
# applies to any untrusted device utility that only exists for Windows.
#
# Containment properties:
#   -nic none        no network device exists in the guest, so the tool cannot
#                    phone home, pull a payload, or exfiltrate anything
#   qcow2 overlay    throwaway guest disk; delete the image to reset completely
#   usb-host by id   only the named vid:pid is exposed, nothing else
#   no shared dirs   no virtfs/9p/spice-folder, so the guest cannot see the host
#
# What this does NOT contain: the device itself. A tool running in the guest
# writes real firmware to real hardware. The VM protects the host, not the
# drive, and nothing on the host can attest to what firmware ends up there.
#
# usage: ./03-isolated-vm.sh --iso PATH --usb vid:pid [options]
#   --iso PATH      Windows installer ISO you supply. Nothing is downloaded here.
#   --usb vid:pid   device to pass through, e.g. 1e3d:198a
#   --disk PATH     guest disk image (default: ./vm/<vid-pid>.qcow2)
#   --size N        guest disk size on first create (default 40G)
#   --mem MB        guest RAM (default 4096)
#   --cpus N        guest vCPUs (default 4)
#   --keep          reuse an existing guest disk instead of refusing
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

ISO=""; USBID=""; IMG=""; SIZE="40G"; MEM=4096; CPUS=4; KEEP=0

while [ $# -gt 0 ]; do
  case "$1" in
    --iso)  ISO="${2:-}"; shift 2 ;;
    --usb)  USBID="${2:-}"; shift 2 ;;
    --disk) IMG="${2:-}"; shift 2 ;;
    --size) SIZE="${2:-}"; shift 2 ;;
    --mem)  MEM="${2:-}"; shift 2 ;;
    --cpus) CPUS="${2:-}"; shift 2 ;;
    --keep) KEEP=1; shift ;;
    -h|--help) sed -n '/^# usage:/,/^set -/p' "$0" | sed 's/^# \{0,1\}//;$d'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -n "$ISO" ] || die "--iso is required. Supply your own Windows installer ISO from https://www.microsoft.com/software-download/windows11 (an evaluation ISO is fine; this never needs activation)."
[ -f "$ISO" ] || die "ISO not found: $ISO"
[ -n "$USBID" ] || die "--usb vid:pid is required"
is_vidpid "$USBID" || die "--usb expects vid:pid in hex, e.g. 1e3d:198a"

# Confirm the device is actually attached before handing it to the guest, so a
# typo cannot silently produce a VM with no passthrough.
usb_sysfs_from_vidpid "$USBID" >/dev/null \
  || die "device $USBID is not plugged in"
info "passing through: $(lsusb -d "$USBID" 2>/dev/null || echo "$USBID")"

if [ -z "$IMG" ]; then
  mkdir -p "$HERE/vm"
  IMG="$HERE/vm/${USBID/:/-}.qcow2"
fi

if [ -f "$IMG" ] && [ "$KEEP" -eq 0 ]; then
  # A guest that has already run an untrusted tool is itself untrusted. Reusing
  # it silently would defeat the point of the throwaway overlay.
  warn "guest disk already exists: $IMG"
  warn "it may have run untrusted software. Delete it for a clean guest, or pass --keep."
  confirm_word KEEP "Type KEEP to reuse it anyway: "
fi

VID="0x${USBID%%:*}"
PID="0x${USBID##*:}"

tool_shell qemu qemu-system-x86_64 "
  set -e
  if [ ! -f '$IMG' ]; then
    echo '### Creating throwaway ${SIZE} guest disk at $IMG'
    qemu-img create -f qcow2 '$IMG' '$SIZE'
  fi

  echo '### Starting isolated VM (no network, USB passthrough of $USBID)'
  exec qemu-system-x86_64 \
    -enable-kvm \
    -machine q35,accel=kvm \
    -cpu host \
    -smp $CPUS \
    -m $MEM \
    -drive file='$IMG',format=qcow2,if=none,id=hd0 \
    -device ich9-ahci,id=ahci \
    -device ide-hd,drive=hd0,bus=ahci.0 \
    -drive file='$ISO',media=cdrom,readonly=on \
    -boot order=dc \
    -device qemu-xhci,id=xhci \
    -device usb-host,bus=xhci.0,vendorid=$VID,productid=$PID \
    -device usb-tablet,bus=xhci.0 \
    -nic none \
    -vga virtio \
    -display gtk,gl=on
"
