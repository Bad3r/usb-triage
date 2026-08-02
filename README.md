# USB triage

Diagnose, contain, and reclaim USB mass-storage devices of unknown provenance:
secondhand sticks, grey-market drives, anything found or given, and anything
that stopped reporting a capacity.

Nothing here is tied to a particular device. Every script takes the target as an
argument, resolves the USB topology from sysfs at runtime, and refuses to touch
anything that is not a removable device on the USB transport.

## What the layers can and cannot do

This is the part worth reading before running anything.

| Layer | Addressed by | Notes |
|---|---|---|
| File-resident malware | `04-verify-and-format.sh` | One wipe pass removes it |
| Fake capacity | `f3probe`, in step 4 | Must be proven *before* formatting |
| Extra USB interfaces (BadUSB at insertion) | `05-gen-udev-rule.sh` | Host-side only |
| Controller firmware | **nothing here** | Not addressable from the host |

**Controller firmware is out of reach.** It lives outside the addressable data
area and survives every format, every overwrite pass, and every partition table
rewrite. No software test on the host can attest to it. A drive that has been
through a vendor reflash tool has had unsigned third-party firmware written to
it, and that stays true no matter what the storage layer reports afterwards.

**Fake capacity is silent.** A drive reporting more space than it physically has
discards data past the real end of flash without an error. Only a write/read
test across the full claimed range detects it, which is why `04` probes before
it formats rather than after.

**Multiple overwrite passes buy nothing on flash.** Wear leveling and the flash
translation layer mean the controller decides which physical cells receive
writes, so coverage of every cell cannot be guaranteed regardless of pass count.
One pass removes the filesystem and any file-resident malware, which is the
entire benefit available at this layer. Additional passes only consume write
cycles. `04-verify-and-format.sh` is single-pass by design.

**Missing USB string descriptors are a counterfeit signal.** Branded retail
drives populate manufacturer, product, and serial. All three absent, combined
with a bare controller-vendor VID, is characteristic of counterfeit or
re-flashed hardware. `01-diagnose.sh` reports them.

## Procedure

Steps 1 and 2 are read-only. Step 3 is optional and only applies to a drive that
reports no capacity at all. Step 4 is destructive.

### 0. Open the case first

Free, and it can end the whole exercise. `Media removed, stopped polling` is the
kernel's message for a removable-media device with no medium, which is exactly
what a card reader with no card reports. A "flash drive" that is really a card
reader with a loose microSD inside is a common grey-market build. If there is a
slot, reseat or replace the card and skip to step 4.

### 1. Diagnose

```sh
sudo ./01-diagnose.sh              # auto-selects the only removable USB device
sudo ./01-diagnose.sh /dev/sdb
sudo ./01-diagnose.sh 1e3d:198a    # by USB id, works with no block node
```

Read-only. Reports identity and string descriptors, forces a SCSI rescan, then
re-enumerates the device through its `authorized` attribute. A condition that
survives re-enumeration is the device controller's, not the host port's. That
one distinction is the cheapest useful result in this repo.

### 2. Ask the controller why

```sh
sudo ./02-sense.sh /dev/sdb
```

Read-only SCSI probe: INQUIRY, TEST UNIT READY, READ CAPACITY, REPORT LUNS,
REQUEST SENSE, START UNIT. Prefers the generic (`/dev/sgN`) node, which accepts
commands even when the block node is size 0. Sense keys worth recognising are
listed at the top of the script; `Not Ready` with ASC `0x3A` means the
controller cannot reach its NAND.

### 3. Firmware revival, contained (optional, high risk)

Only for a monolithic drive that reports no medium. A controller in that state
has lost or never had a valid flash translation layer, and the only thing that
rebuilds one is the vendor mass-production utility (MPTool / UMPTool), which
also reflashes controller firmware.

**Understand the trade.** These are unsigned Windows binaries redistributed
through forum mirrors, and that tool category is what is used to *build* BadUSB
devices. Running one is the reason for the containment below.

```sh
./03-isolated-vm.sh --iso ~/win11.iso --usb 1e3d:198a
```

Containment: no network device exists in the guest (`-nic none`), the guest disk
is a throwaway qcow2, only the named vid:pid is passed through, and there are no
shared folders. Supply your own Windows ISO from Microsoft; nothing is
downloaded here. The VM protects the host. It does not protect the drive, and
nothing on the host can attest to what firmware ends up on it.

Install the host protection rule from step 5 **before** plugging the drive back
into the host after any reflash.

### 4. Verify capacity, then wipe and format

```sh
sudo ./04-verify-and-format.sh /dev/sdb --label SCRATCH --fs exfat --scheme mbr
```

Destructive. Refuses a non-removable or non-USB target, refuses anything with a
stacked LUKS/LVM/md device on it or backing a live system path or swap, unmounts
what it finds, and requires typing `ERASE` and then `GOOD` at two separate
gates.

`f3probe` proves real capacity before the filesystem is built. Formatting a
drive that lies about its size produces a volume that silently eats data, and
testing afterwards means discovering that with data already on it.

- `--fs` accepts `exfat` (default), `ntfs`, `vfat`, `ext4`
- `--scheme mbr` (default) is the broadly compatible choice for a removable
  volume: older Windows, car head units, TVs, BIOS-only machines. Use `gpt` if
  only modern hosts matter.
- `--skip-probe` and `--skip-fill` exist for a drive whose capacity is already
  proven. Skipping the probe means fake capacity will not be detected.

### 5. Restrict what the device is allowed to be

```sh
./05-gen-udev-rule.sh 1e3d:198a --allow 08          # print rule + NixOS snippet
sudo ./05-gen-udev-rule.sh 1e3d:198a --allow 08 --install
```

A device can advertise more than one interface. One that comes back from a
reflash advertising an HID interface types into your session the moment it is
plugged in. The generated rule refuses to authorize any interface from that
device outside the allowlist, defaulting to class `08` (mass storage) only.

Requires Linux >= 4.16 for per-interface authorization. On NixOS use the printed
`services.udev.extraRules` snippet so the rule survives a rebuild; a file in
`/etc/udev/rules.d` does not.

## Files

| File | Writes to device? | Purpose |
|---|---|---|
| `lib/common.sh` | no | Device resolution, safety interlocks, tool fetching |
| `01-diagnose.sh` | no | Identity, string descriptors, rescan, USB port reset |
| `02-sense.sh` | no | SCSI sense probe via the generic node |
| `03-isolated-vm.sh` | no (host) | Network-isolated Windows VM, single USB passthrough |
| `04-verify-and-format.sh` | **yes, destructive** | Capacity proof, single-pass wipe, partition, filesystem, verify |
| `05-gen-udev-rule.sh` | no | Generates a per-device interface allowlist |

Missing tools (`sg3_utils`, `f3`, `qemu`, `exfatprogs`, `ntfs3g`, `dosfstools`,
`e2fsprogs`) are fetched on demand via `nix shell` when they are not on `PATH`.

## Standing caveat

None of this attests to controller firmware. A drive that has been through step
3 should be treated as a scratch device for data you do not care about: keep the
udev rule installed, and never use it for anything sensitive or on a machine you
care about.

## Case study

`docs/case-chipsbnk-1e3d-198a.md` records the ChipsBnk `1e3d:198a` diagnosis
these scripts were written for, including the evidence chain that identified the
fault as the device's own controller.
