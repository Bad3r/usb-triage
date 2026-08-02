# Untrusted removable media triage

Establish what a USB stick or memory card of unknown provenance actually is,
contain it while you find out, and either reclaim it or conclude that you
should not.

Secondhand and grey-market drives, media that was found or given, counterfeit
capacity, BadUSB, and drives that stopped reporting a capacity at all. Nothing
here is tied to a particular device: every script takes its target as an
argument, resolves USB topology from sysfs at runtime, and refuses to touch
anything that is not removable media on the USB or MMC transport.

This project answers "what can be established about this device", not "how
should storage be configured". For the latter, see
[Linux Storage, Filesystem, Partitioning, and Encryption Guide](https://github.com/Bad3r/Linux-Storage-Filesystem-Partitioning-Encryption-Guide).

## Read this first

[`docs/threat-model.md`](docs/threat-model.md) is the substance of the project.
The short version:

| Layer | Addressed by | Residual |
|---|---|---|
| Files | `06` reports, `04` destroys | Shape-based, not content-based |
| Filesystem metadata | Read-only hardened mount, or none | The mount is the exposure |
| Fake capacity | `f3probe`, before formatting | Must run before data exists |
| Extra USB interfaces | `05` interface allowlist | Host-side only |
| Controller firmware | **nothing** | Not observable from the host |

Formatting addresses one layer. Multiple overwrite passes buy nothing on flash,
because wear leveling and the FTL mean the controller picks the cells. Fake
capacity fails silently and must be proven before a filesystem exists. Controller
firmware is out of reach, and a device that passes every check here can still be
hostile.

## Procedure

Steps 1, 2, and 3 are read-only. Step 4 is optional and high risk. Step 5 is
destructive.

### 0. Open the case first

Free, and it can end the whole exercise. `Media removed, stopped polling` is the
kernel's message for a removable-media device with no medium, which is exactly
what a card reader with no card reports. A "flash drive" that is really a card
reader with a loose microSD inside is a common grey-market build. If there is a
slot, reseat or replace the card and skip to step 5.

### 1. Identify

```sh
sudo ./01-diagnose.sh              # auto-selects the only removable USB device
sudo ./01-diagnose.sh /dev/disk/by-id/usb-...
sudo ./01-diagnose.sh 1e3d:198a    # by USB id, works with no block node
```

Read-only. Reports identity and string descriptors, forces a SCSI rescan, then
re-enumerates the device through its `authorized` attribute. A condition that
survives re-enumeration belongs to the device controller, not the host port.
That distinction is the cheapest useful result here.

### 2. Ask the controller why

```sh
sudo ./02-sense.sh /dev/sdb
```

Read-only SCSI probe: INQUIRY, TEST UNIT READY, READ CAPACITY, REPORT LUNS,
REQUEST SENSE, START UNIT. Prefers the generic (`/dev/sgN`) node, which accepts
commands even when the block node is size 0. `Not Ready` with ASC `0x3A` means
the controller cannot reach its NAND.

### 3. Inspect the contents, safely

```sh
sudo ./06-inspect-media.sh /dev/disk/by-id/usb-...          # hardened ro mount
sudo ./06-inspect-media.sh /dev/sdb --image /tmp/stick.img  # capture, mount nothing
```

Reports device identity, every advertised USB interface, the partition table,
and a per-filesystem inventory. Flags autorun descriptors, shortcuts,
executables, double extensions, right-to-left-override names, and hidden
top-level entries.

It reports; it does not scan contents, clean, or quarantine, and it never
executes anything from the medium. Mounts are `ro,nodev,nosuid,noexec`.

**The mount is itself the risk.** Kernel filesystem drivers parse
attacker-controlled metadata. Prefer `--image` and inspect elsewhere, or work
inside the VM from step 4, when the host matters.

### 4. Firmware revival, contained (optional, high risk)

Only for a monolithic drive that reports no medium. A controller in that state
has lost or never had a valid flash translation layer, and only the vendor
mass-production utility (MPTool / UMPTool) rebuilds one. Those are unsigned
Windows binaries from forum mirrors, and that tool category is what is used to
*build* BadUSB devices.

```sh
./03-isolated-vm.sh --iso ~/win11.iso --usb 1e3d:198a
```

No network device exists in the guest, the guest disk is a throwaway qcow2, only
the named vid:pid is passed through, and there are no shared folders. Supply
your own Windows ISO; nothing is downloaded here. The VM protects the host. It
does not protect the drive, and afterwards nothing on the host can attest to the
firmware.

Install the step 6 rule **before** plugging the drive back in.

### 5. Verify capacity, then wipe and format

```sh
sudo ./04-verify-and-format.sh /dev/disk/by-id/usb-... --label SCRATCH --fs exfat
```

Destructive. Prefer a by-id path: it still names the same hardware after a
replug, and `sdX` does not survive re-enumeration. The script refuses a
partition, a non-removable or non-USB target, and anything with a stacked
LUKS/LVM/md device or backing a live system path or swap. It shows the
persistent identity at the gate and requires typing `ERASE` and then `GOOD`.

`f3probe` proves real capacity before the filesystem is built.

- `--fs` accepts `exfat` (default), `ntfs`, `vfat`, `ext4`
- `--scheme mbr` (default) is the broadly compatible choice for removable media:
  older Windows, car head units, TVs, BIOS-only machines. `gpt` for modern hosts
- `--skip-probe` and `--skip-fill` for a drive already proven. Skipping the probe
  means fake capacity will not be detected

### 6. Restrict what the device is allowed to be

```sh
./05-gen-udev-rule.sh 1e3d:198a --allow 08          # print rule + NixOS snippet
sudo ./05-gen-udev-rule.sh 1e3d:198a --allow 08 --install
```

A device can advertise more than one interface. One that comes back from a
reflash advertising HID types into your session the moment it is plugged in. The
generated rule refuses to authorize any interface outside the allowlist,
defaulting to class `08` (mass storage) only.

Requires Linux >= 4.16. On NixOS use the printed `services.udev.extraRules`
snippet so the rule survives a rebuild; a file in `/etc/udev/rules.d` does not.

## Files

| File | Writes to device? | Purpose |
|---|---|---|
| `lib/common.sh` | no | Target resolution (by-id, sdX, vid:pid), safety interlocks, tool fetching |
| `01-diagnose.sh` | no | Identity, string descriptors, rescan, USB port reset |
| `02-sense.sh` | no | SCSI sense probe via the generic node |
| `06-inspect-media.sh` | no | Interface enumeration, hardened read-only content inventory |
| `03-isolated-vm.sh` | no (host) | Network-isolated Windows VM, single USB passthrough |
| `04-verify-and-format.sh` | **yes, destructive** | Capacity proof, single-pass wipe, partition, filesystem, verify |
| `05-gen-udev-rule.sh` | no | Per-device interface allowlist |

Missing tools (`sg3_utils`, `f3`, `qemu`, `exfatprogs`, `ntfs3g`, `dosfstools`,
`e2fsprogs`) are fetched on demand via `nix shell` when not on `PATH`.

## Disposition

Once a device has been through step 4, the honest options are scratch use only
(data you would not mind losing, host you would not mind reinstalling, allowlist
installed) or physical destruction. There is no third option in which it becomes
trustworthy again. If the data or the host matters, a new drive from a retail
channel costs less than the time this procedure takes.

## Documents

- [Threat model](docs/threat-model.md): what each layer covers, provenance
  signals, and where the hard boundary is.
- [Case study: ChipsBnk 1e3d:198a](docs/case-chipsbnk-1e3d-198a.md): the
  zero-capacity diagnosis these scripts were written for, and the evidence chain
  that placed the fault in the device's own controller.
