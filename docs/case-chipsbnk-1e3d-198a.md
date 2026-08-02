# Case study: ChipsBnk `1e3d:198a`, zero capacity

The device these scripts were originally written for. Kept because the reasoning
chain generalizes even though the hardware was disposed of.

## Findings

Diagnosed 2026-08-02. All findings from read-only inspection plus one USB port
reset.

| Property | Value |
|---|---|
| Kernel device | `/dev/sda` (USB transport, `removable=1`) |
| USB ID | `1e3d:198a` Chipsbank Microelectronics |
| SCSI inquiry | `ChipsBnk  Flash Disk  5.00`, ANSI 2 |
| String descriptors | `Mfr=0, Product=0, SerialNumber=0` (none present) |
| Interfaces | 1, class `08` / sub `06` / proto `50` (mass storage, bulk-only) |
| MaxPower | 100 mA, bus powered |
| Reported capacity | **0** |
| Kernel state | `sd 0:0:0:0: [sda] Media removed, stopped polling` |

## What the evidence meant

**The fault was in the device, not the host.** The zero-capacity condition
survived both a SCSI rescan and a full USB re-enumeration via
`/sys/bus/usb/devices/3-7/authorized`. Anything that survives re-enumeration is
the device's own controller reporting the condition. This is the single most
useful discriminator in the whole procedure and costs nothing to run.

**Missing string descriptors are a counterfeit signal.** Branded retail drives
populate manufacturer, product, and serial. All three absent, combined with a
bare controller-vendor VID rather than a brand VID, is characteristic of
counterfeit or re-flashed hardware.

**`Media removed, stopped polling` is card-reader behaviour.** It is the
kernel's message for a removable-media device with no medium present, which is
exactly what a card reader with no card reports. Combined with the low 100 mA
draw, there was a real chance this was a card reader with a loose microSD inside
rather than a monolithic flash drive, a common grey-market build. Opening the
case before any firmware work is free and can end the exercise immediately.

**Zero capacity means nothing to format.** There was no capacity, therefore
nothing to partition, wipe, or format. Formatting was never an available option.

## What would have come next

A Chipsbank controller reporting no medium has lost or never had a valid flash
translation layer. The only thing that rebuilds one is the vendor
mass-production utility (MPTool / UMPTool), which also reflashes controller
firmware.

`1e3d:198a` is a Chipsbank default and does not pin down the chip model, and the
MPTool must match it. ChipGenius, run inside the VM, queries the controller and
reports chip model plus flash ID. Community VID/PID to controller mappings live
at `flashboot.ru` (iFlash database) and `usbdev.ru`. Neither is vouched for
here.

These tools are unsigned Windows binaries redistributed through forum mirrors,
and that tool category is what is used to *build* BadUSB devices. That is the
entire reason `03-isolated-vm.sh` exists.

## Reproducing the host protection rule

The original static rule is preserved at
`../examples/99-chipsbnk-hid-block.rules`. The generator produces an equivalent:

```sh
./05-gen-udev-rule.sh 1e3d:198a --allow 08
```
