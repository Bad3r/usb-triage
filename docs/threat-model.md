# Threat model for removable media of unknown provenance

[Project home](../README.md) | [Case study](case-chipsbnk-1e3d-198a.md)

The question this project answers is not "how should this drive be configured"
but "what about this drive can be established at all". Those are different
questions, and most of the useful answers are negative.

## Layers, and what reaches them

| Layer | What lives there | Addressed by | Residual |
|---|---|---|---|
| Files | Documents, executables, autorun descriptors, deceptive names | `06-inspect-media.sh` reports; `04-verify-and-format.sh` destroys | Reporting is shape-based, not content-based |
| Filesystem metadata | Crafted structures that exploit kernel parsers | Read-only mount with `nodev,nosuid,noexec`, or no mount at all | Mounting is itself the exposure |
| Partition/capacity | Fake size that discards writes past real flash | `f3probe` before formatting | Must run before data exists |
| USB interfaces | Extra HID or network interfaces (BadUSB) | `05-gen-udev-rule.sh` interface allowlist | Host-side only; other hosts unprotected |
| Controller firmware | Re-flashed or malicious controller behaviour | **nothing here** | Not observable from the host |

The table reads top to bottom in increasing order of how little can be done.

## The four claims worth internalising

**Formatting addresses one layer.** It removes the filesystem and anything
file-resident. It does not touch controller firmware, does not correct a
fake-capacity lie, and does not remove an extra USB interface. A drive that has
been formatted is a drive whose *files* are gone.

**Multiple overwrite passes buy nothing on flash.** Wear leveling and the flash
translation layer mean the controller decides which physical cells receive
writes. Coverage of every cell cannot be guaranteed regardless of pass count.
One pass removes the filesystem and any file-resident malware, which is the
entire benefit available at this layer; further passes only consume write
cycles. Multi-pass doctrine descends from magnetic media and does not transfer.

**Fake capacity fails silently.** A drive reporting more space than it
physically has discards writes past the real end of flash without an error, and
the loss surfaces only when the data is read back. Detection requires a
write/read test across the full claimed range. Doing that *after* formatting
means discovering the lie with real data already on it, which is why the order
in `04-verify-and-format.sh` is not negotiable.

**Controller firmware is out of reach.** It lives outside the addressable data
area, survives every format and every overwrite pass, and no software test on
the host can attest to it. This is the hard boundary of the whole project. A
device that passes every check here can still be hostile.

## Provenance signals

None is conclusive alone. Together they justify treating a device as suspect.

- **No USB string descriptors.** Branded retail media populates manufacturer,
  product, and serial. All three absent is characteristic of counterfeit or
  re-flashed hardware. `01-diagnose.sh` reports them.
- **Bare controller-vendor VID.** A VID belonging to a controller silicon vendor
  rather than a drive brand suggests the device was assembled or re-flashed
  outside a retail supply chain.
- **More than one interface.** A storage device advertising an HID interface has
  no legitimate reason to. `06-inspect-media.sh` enumerates them.
- **No by-id serial.** Without a serial descriptor the kernel synthesizes a name
  that is stable only until the device is unplugged, which also means
  destructive commands cannot be pinned to a persistent identity.
- **Capacity that is a suspiciously round marketing number** on a device with
  none of the above.

## Why `03-isolated-vm.sh` exists

Reviving a controller that has lost its flash translation layer requires the
vendor mass-production utility (MPTool / UMPTool). These are unsigned Windows
binaries redistributed through forum mirrors, and that tool category is what is
used to *build* BadUSB devices. Running one is a deliberate decision to execute
untrusted code against untrusted hardware.

The VM contains the host: no network device exists in the guest, the guest disk
is a throwaway overlay, only the named device is passed through, and there are
no shared folders. It does not contain the device. A tool running in the guest
writes real firmware to real hardware, and afterwards nothing on the host can
say what that firmware does.

## Disposition

Once a device has been through a vendor reflash tool, the honest options are:

1. **Scratch use only.** Data you would not mind losing or disclosing, on a
   machine you would not mind reinstalling, with the interface allowlist
   installed.
2. **Physical destruction.** The only disposition that addresses the firmware
   layer.

There is no third option in which the device becomes trustworthy again. If the
data or the host matters, the correct answer is usually a new drive from a
retail channel, which costs less than the time spent on this procedure.
