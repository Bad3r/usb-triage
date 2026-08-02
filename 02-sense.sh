#!/usr/bin/env bash
# Read-only SCSI sense probe. Answers the question "why does this device report
# no medium" by asking the controller directly, rather than inferring it from
# kernel messages.
#
# The sequence is INQUIRY, TEST UNIT READY, READ CAPACITY, REPORT LUNS,
# REQUEST SENSE, START UNIT, then READ CAPACITY again. All are non-destructive.
#
# Sense keys worth recognising:
#   Not Ready / ASC 0x3A  medium not present. The controller cannot reach its
#                         NAND, or there is genuinely no card in a card reader.
#   Not Ready / ASC 0x04  becoming ready. Retry; the device is still spinning up.
#   Medium Error / 0x30   incompatible or failing media.
#   Hardware Error / 0x44 internal controller failure.
#
# usage: sudo ./02-sense.sh [/dev/sdX | vid:pid]
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

need_root
resolve_target "${1:-}"
[ -n "${TARGET_DEV:-}" ] || die "no block node for this device; nothing to send SCSI commands to"

hdr "Load sg module so SCSI commands work even with no medium present"
modprobe sg 2>&1 || warn "modprobe sg failed; falling back to the block node"
sleep 1

# The generic node is preferred: it accepts commands on a device whose block
# node is size 0. Resolved from the device itself, not a fixed SCSI address.
TGT="$(scsi_generic_of_block "$TARGET_BASE" || echo "$TARGET_DEV")"
info "target for SCSI commands: $TGT"

tool_shell sg3_utils sg_inq "
  echo '### INQUIRY (standard)';               sg_inq -v '$TGT' 2>&1 | head -30
  echo; echo '### TEST UNIT READY';            sg_turs -v '$TGT' 2>&1 | head -20
  echo; echo '### READ CAPACITY (16)';         sg_readcap -l '$TGT' 2>&1 | head -15
  echo; echo '### REPORT LUNS';                sg_luns '$TGT' 2>&1 | head -15
  echo; echo '### REQUEST SENSE';              sg_requests -v '$TGT' 2>&1 | head -20
  echo; echo '### START UNIT (load medium)';   sg_start --start '$TGT' 2>&1 | head -10
  sleep 3
  echo; echo '### READ CAPACITY after START UNIT'; sg_readcap -l '$TGT' 2>&1 | head -15
"

hdr "Capacity after probe"
printf 'sysfs size (512b sectors): '; cat "/sys/block/$TARGET_BASE/size"

hdr "dmesg tail"
dmesg | tail -15
