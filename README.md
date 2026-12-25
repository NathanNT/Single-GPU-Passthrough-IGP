# GPU passthrough with integrated graphics

Give your graphics card to a Windows VM while Linux keeps its own screen on the integrated graphics (iGPU).
One command detects the hardware, shows what it will change and does the work.

> **Status:** tested on a simulated PC only. This rewrite has not run on real hardware yet, so keep a way to
> undo changes (another PC over SSH, or a live USB stick).

## What you need

- A CPU with integrated graphics, and an AMD, NVIDIA or Intel graphics card
- One monitor plugged into the **motherboard** and one into the **graphics card** (or one monitor with two inputs)
- Arch, Debian, Ubuntu, Fedora or openSUSE, or a distribution based on them, with systemd and `flock` (util-linux)
- In the BIOS:
  - virtualization: VT-x and VT-d (Intel), or SVM and IOMMU (AMD)
  - integrated graphics enabled and set as the primary display

## Quick start

```sh
git clone https://github.com/NathanNT/Single-GPU-Passthrough-IGP
cd Single-GPU-Passthrough-IGP
sudo bash gpu-passthrough setup --dry-run   # only shows the plan
sudo bash gpu-passthrough setup
```

Reboot when asked. If the IOMMU was off, setup asks you to run it a second time after the reboot.
From then on the command is installed:

```sh
sudo gpu-passthrough status                         # is everything ready?
sudo gpu-passthrough create-vm win11 ~/Win11.iso    # skip if you already have a VM
# install Windows from virt-manager, then shut the VM down
sudo gpu-passthrough attach win11                   # give it the card
sudo gpu-passthrough input win11                    # optional: share keyboard and mouse
```

Start the VM from virt-manager: Windows appears on the monitor plugged into the card.
Install the graphics driver in Windows. With `input`, press both Ctrl keys to switch between Linux and Windows.

## Two modes

| | `reserved` (default) | `shared` |
|---|---|---|
| Linux can use the card | Never | When the VM is off |
| Starting the VM | Nothing changes on Linux | **Closes your desktop session**, then reopens it on the iGPU |
| Reliability | Best | Depends on the card: some do not reset properly |

Switch with `sudo gpu-passthrough setup --mode shared` (or `reserved`). When leaving
`reserved`, reboot if the card is still on `vfio-pci`, then check `sudo gpu-passthrough status`.
The shared-mode hook will refuse to stop the desktop until the host driver is back.

Before reserving a card, setup checks that another GPU has both a display driver and a connected
monitor. Connect the motherboard output and turn on the monitor before running setup.

A PC without integrated graphics can use `shared` too, but Linux has no display while the VM runs.

## Commands

| Command | What it does |
|---|---|
| `setup` | Prepares the PC. Safe to run again |
| `status` | Checks the IOMMU, the hook and the card |
| `create-vm <name> <iso>` | Creates a Windows VM with half of the memory and CPU threads |
| `attach [vm]` / `detach [vm]` | Gives the card to a VM, or takes it back |
| `input [vm]` | Shares a USB keyboard and mouse with the VM |
| `recover` | Retries restoring the drivers, text consoles or desktop after the VM has stopped |
| `uninstall` | Undoes `setup`. Packages and VMs are kept |

## How it works

A card can only go to a VM once Linux has let go of it, and it must be handled by the `vfio-pci` driver.

- **reserved:** `vfio-pci` takes the card at boot, before the graphics driver.
- **shared:** a libvirt hook runs each time a VM that has the card starts or stops:
  1. stop the desktop and wait until no program uses the card
  2. move the card, and only the card, to `vfio-pci`
  3. start the desktop again, which now only finds the iGPU
  4. when the VM stops, give the card back to its driver

If step 1 or 2 fails, the hook refuses the VM and tries to restore Linux.
If restoration fails, it keeps the pending recovery steps in `/run/gpu-passthrough` until recovery or reboot.
After the VM stops, check the log, resolve the reported problem and run `sudo gpu-passthrough recover`.
Then run `sudo gpu-passthrough status` before starting another VM.
VMs that do not have the card are ignored, whatever their name.

Setup records the PCI address, vendor, device ID and class of each card function. Before replacing
a card or selecting a different one, use `sudo gpu-passthrough detach VM` on each affected VM.
If the card has already been removed, detach still uses the saved addresses. After changing hardware,
check the addresses with `lspci -D` and review `sudo gpu-passthrough setup --dry-run --gpu ADDRESS`
before explicitly selecting a replacement. Identical models can have identical PCI IDs.
For installations without saved IDs, rerun setup from this checkout before using the updated hook.

If a device change fails, the command tries to undo the changes it made to the VM.
If libvirt also rejects the undo, inspect the devices in virt-manager before starting the VM.

## Troubleshooting

Start with `sudo gpu-passthrough status`. VM starts are logged in `/var/log/gpu-passthrough.log`.

| Problem | What to try |
|---|---|
| "the IOMMU is off" | Enable VT-d or IOMMU in the BIOS |
| "shares its IOMMU group" | Use another PCIe slot or update the BIOS |
| "has no IOMMU group" | Check VT-d or IOMMU in the BIOS. Every function, including audio, needs a group |
| Failed initramfs rebuild | Fix the reported problem and repeat the same setup or uninstall command before rebooting |
| "still used by" | Close the program that is named, then start the VM again |
| Linux shows up on the card's monitor | Set the iGPU as primary display in the BIOS |
| Black screen in Windows | Wait 10 minutes for Windows Update, or install the driver through the virt-manager window |
| No sound | Select the card's HDMI/DisplayPort output in Windows. `attach` also passes its audio device |
| Linux has no display after `setup` | Check the motherboard display output. From SSH, run `sudo gpu-passthrough uninstall` and reboot after it succeeds. For a one-time boot, remove any `vfio-pci.ids=...` added by setup and add `module_blacklist=vfio_pci` in the boot menu |

## Coming from the previous version

Run `setup`. The old hooks are moved to `/var/lib/gpu-passthrough/old-version`, nothing is deleted.

## Tests

```sh
bash tests/run.sh
```

They build a fake PC in a temporary folder. They need neither root nor a graphics card.

## Credits

Based on [Single-GPU-passthrough-amd-nvidia](https://github.com/ilayna/Single-GPU-passthrough-amd-nvidia) by ilayna,
and on the work of [RisingPrism](https://gitlab.com/risingprismtv/single-gpu-passthrough),
[YuriAlek](https://gitlab.com/YuriAlek) and [The Passthrough Post](https://passthroughpo.st/).
Licensed under the [GPL v3](LICENSE).
