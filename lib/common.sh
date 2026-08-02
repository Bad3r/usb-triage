#!/usr/bin/env bash
# Shared helpers for the USB triage scripts. Source, do not execute.

[ -n "${_USB_TRIAGE_COMMON:-}" ] && return 0
_USB_TRIAGE_COMMON=1

die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARN: $*" >&2; }
info() { echo "$*"; }
hdr()  { echo; echo "### $*"; }

need_root() { [ "$(id -u)" -eq 0 ] || die "must run as root"; }

have() { command -v "$1" >/dev/null 2>&1; }

# tool <nixpkgs-attr> <command> [args...]
# Prefers the command on PATH. `nix shell --command` is the correct form here:
# `nix run nixpkgs#<attr> -- <cmd>` would pass <cmd> as an argument to the
# package's mainProgram rather than running it.
tool() {
  local attr="$1" cmd="$2"
  shift 2
  if have "$cmd"; then
    "$cmd" "$@"
  elif have nix; then
    nix shell --accept-flake-config "nixpkgs#$attr" --command "$cmd" "$@"
  else
    die "'$cmd' not found (nixpkgs attribute: $attr) and nix is unavailable"
  fi
}

# tool_shell <nixpkgs-attr> <script>
# Runs a multi-command script with the package on PATH, fetching it only when
# none of its binaries are already present.
tool_shell() {
  local attr="$1" probe="$2" script="$3"
  if have "$probe"; then
    bash -c "$script"
  elif have nix; then
    nix shell --accept-flake-config "nixpkgs#$attr" --command bash -c "$script"
  else
    die "'$probe' not found (nixpkgs attribute: $attr) and nix is unavailable"
  fi
}

is_vidpid() { [[ "$1" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]]; }

# usb_sysfs_from_block <sdX> -> /sys/bus/usb/devices/<port>
# Walks up from the SCSI device until a directory carrying idVendor is found.
# The depth is not fixed: a device behind a hub sits deeper, and the USB
# interface directory (e.g. 3-7:1.0) carries bInterfaceClass but no idVendor.
usb_sysfs_from_block() {
  local base="$1" p
  p="$(readlink -f "/sys/block/$base/device" 2>/dev/null)" || return 1
  while [ -n "$p" ] && [ "$p" != "/" ]; do
    [ -e "$p/idVendor" ] && { echo "$p"; return 0; }
    p="$(dirname "$p")"
  done
  return 1
}

# usb_sysfs_from_vidpid <vid:pid> -> /sys/bus/usb/devices/<port>
usb_sysfs_from_vidpid() {
  local vid="${1%%:*}" pid="${1##*:}" d
  for d in /sys/bus/usb/devices/*; do
    [ -e "$d/idVendor" ] || continue
    [ "$(cat "$d/idVendor")" = "${vid,,}" ] || continue
    [ "$(cat "$d/idProduct")" = "${pid,,}" ] || continue
    readlink -f "$d"
    return 0
  done
  return 1
}

# block_from_vidpid <vid:pid> -> /dev/sdX
# A device with no medium still enumerates a block node, so this can succeed
# even when the drive reports zero capacity.
block_from_vidpid() {
  local want="$1" d base usb vid pid
  for d in /sys/block/sd*; do
    [ -e "$d" ] || continue
    base="$(basename "$d")"
    usb="$(usb_sysfs_from_block "$base")" || continue
    vid="$(cat "$usb/idVendor")"; pid="$(cat "$usb/idProduct")"
    [ "$vid:$pid" = "${want,,}" ] || continue
    echo "/dev/$base"
    return 0
  done
  return 1
}

vidpid_of_block() {
  local usb
  usb="$(usb_sysfs_from_block "$1")" || return 1
  echo "$(cat "$usb/idVendor"):$(cat "$usb/idProduct")"
}

# scsi_generic_of_block <sdX> -> /dev/sgN
scsi_generic_of_block() {
  local sg
  sg="$(basename "$(echo "/sys/block/$1/device/scsi_generic/"* )" 2>/dev/null)"
  case "$sg" in
    sg[0-9]*) [ -e "/dev/$sg" ] && { echo "/dev/$sg"; return 0; } ;;
  esac
  return 1
}

# byid_of_block <sdX> -> stable /dev/disk/by-id path, most specific first
# Prefers a usb- link (carries vendor, model, and serial) over wwn-, which is
# opaque. Counterfeit drives often expose no serial, in which case the kernel
# synthesizes a name that is stable only while the device stays plugged in.
byid_of_block() {
  local base="$1" l target
  for pref in 'usb-' 'ata-' 'scsi-' 'wwn-' ''; do
    for l in /dev/disk/by-id/"$pref"*; do
      [ -L "$l" ] || continue
      case "$(basename "$l")" in *-part[0-9]*) continue ;; esac
      target="$(readlink -f "$l")"
      [ "$target" = "/dev/$base" ] && { echo "$l"; return 0; }
    done
  done
  return 1
}

# resolve_target <arg> -> sets TARGET_DEV, TARGET_BASE, TARGET_USB,
#                              TARGET_VIDPID, TARGET_BYID
# shellcheck disable=SC2034  # these are the function's output, read by callers
# <arg> may be /dev/disk/by-id/..., /dev/sdX, sdX, or vid:pid. An empty arg
# auto-selects when exactly one removable USB block device is present.
resolve_target() {
  local arg="${1:-}"

  if [ -z "$arg" ]; then
    local found=() d base
    for d in /sys/block/sd*; do
      [ -e "$d" ] || continue
      base="$(basename "$d")"
      [ "$(cat "$d/removable" 2>/dev/null)" = "1" ] || continue
      usb_sysfs_from_block "$base" >/dev/null || continue
      found+=("$base")
    done
    case "${#found[@]}" in
      0) die "no removable USB block device found. Pass a by-id path, /dev/sdX, or vid:pid." ;;
      1) arg="${found[0]}" ;;
      *) die "multiple removable USB devices (${found[*]}). Name one explicitly." ;;
    esac
  fi

  if is_vidpid "$arg"; then
    TARGET_VIDPID="${arg,,}"
    TARGET_USB="$(usb_sysfs_from_vidpid "$TARGET_VIDPID")" \
      || die "no USB device matching $TARGET_VIDPID is plugged in"
    TARGET_DEV="$(block_from_vidpid "$TARGET_VIDPID" || true)"
    TARGET_BASE="${TARGET_DEV#/dev/}"
    [ -n "$TARGET_BASE" ] && TARGET_BYID="$(byid_of_block "$TARGET_BASE" || true)"
    return 0
  fi

  local given="$arg"
  [ "${given#/dev/}" = "$given" ] && [ "${given#/}" = "$given" ] && given="/dev/$given"
  [ -b "$given" ] || die "$given is not a block device"
  # by-id entries are symlinks; the interlocks and sysfs lookups need the
  # kernel name behind them.
  TARGET_DEV="$(readlink -f "$given")"
  TARGET_BASE="$(basename "$TARGET_DEV")"
  TARGET_USB="$(usb_sysfs_from_block "$TARGET_BASE" || true)"
  TARGET_VIDPID="$(vidpid_of_block "$TARGET_BASE" || true)"
  TARGET_BYID="$(byid_of_block "$TARGET_BASE" || true)"
}

# assert_whole_disk <dev> -- the destructive path repartitions, so a partition
# or mapper target is always a mistake rather than a narrower request.
assert_whole_disk() {
  local dev="$1" type
  type="$(lsblk -ndo TYPE "$dev" 2>/dev/null || true)"
  [ "$type" = "disk" ] \
    || die "$dev is a '$type', not a whole disk. Pass the parent device."
}

# assert_usb_removable <dev> -- transport and removable-flag interlock
assert_usb_removable() {
  local dev="$1" base
  base="$(basename "$dev")"
  [ "$(cat "/sys/block/$base/removable" 2>/dev/null)" = "1" ] \
    || die "$dev is not removable. Refusing."
  [ "$(lsblk -ndo TRAN "$dev" 2>/dev/null)" = "usb" ] \
    || die "$dev is not on the USB transport. Refusing."
}

# assert_not_system_disk <dev> -- refuses anything backing a live system path,
# active swap, or a stacked mapper.
#
# Comparing device names against `findmnt /` is not enough: with root on LUKS or
# LVM the mount source is /dev/mapper/..., whose name has no textual relation to
# the disk underneath it. lsblk walks the full holder stack, so a mapper sitting
# on the target shows up in the target's own subtree.
assert_not_system_disk() {
  local dev="$1" path type mps mp
  while read -r path type mps; do
    case "$type" in
      crypt|lvm|raid*|dm|md)
        die "$dev has a stacked $type device on it ($path). Refusing." ;;
    esac
    [ -n "$mps" ] || continue
    # lsblk escapes a second mountpoint on the same device as a literal \x0a.
    for mp in ${mps//\\x0a/ }; do
      case "$mp" in
        '[SWAP]')
          die "$dev backs active swap ($path). Refusing." ;;
        /|/boot|/boot/efi|/efi|/nix|/nix/store|/usr|/var|/etc|/home)
          die "$dev backs $mp via $path. Refusing." ;;
      esac
    done
  done < <(lsblk -nro PATH,TYPE,MOUNTPOINTS "$dev" 2>/dev/null || true)
  return 0
}

confirm_word() {
  local word="$1" prompt="$2" answer
  read -r -p "$prompt" answer
  [ "$answer" = "$word" ] || die "not confirmed"
}
