# CRUX Forge

A guided, `archinstall`-style installer for [CRUX Linux](https://crux.nu), run from an Arch Linux live USB. It is a fork of [oddlama/gentoo-install](https://github.com/oddlama/gentoo-install) (via exherbo-forge) with a CRUX-themed TUI and a CRUX-specific install back end (`pkgutils`, `prt-get`, BSD-style `rc.d`, no systemd).

> **Status: untested on real hardware.** The install flow was dry-run against stubbed tools (including failure paths), but never on a real CRUX install. Things I could not verify:
> - the CRUX ISO URL and the package layout inside the ISO (the installer discovers it at run time),
> - exact port names and rc scripts in the third-party collections,
> - upstream binary asset names for Zen, Floorp, Waterfox, Chrome and Brave,
> - the `xone` build and firmware step.
>
> Try it in a VM first and expect to fix things. Issues and PRs welcome.

## How it works

CRUX has no installer script and ships its base system as prebuilt packages on the ISO. CRUX Forge runs from the **Arch ISO**, downloads the CRUX ISO, unpacks the core packages into your new root, registers them with `pkgadd`, then builds everything else with the ports system.

1. Partitions the disk (auto or your own layout, optional LUKS), formats and mounts it.
2. Fetches the CRUX ISO (or uses `CRUX_ISO_FILE`), checks its sha256 and unpacks the core packages.
3. Configures ports (core, opt, xorg, contrib and, when needed, third-party collections) and syncs them.
4. Builds the Linux kernel by hand (CRUX has no distribution kernel), with optional tuning, then generates a dracut initramfs.
5. Installs GRUB (EFI) or an EFI stub entry via `efibootmgr`.
6. Sets up the network, users, sudo, GPU drivers, audio, desktop / window manager, login manager, browser and extra packages.

## Features

- **Encryption:** LUKS on the root partition (dracut `crypt` module).
- **Kernel:** stable / longterm / mainline from kernel.org or a pinned version; live-modules or full config; CPU optimisation, preemption model, tick rate, sched_ext.
- **Network:** plain wired (dhcpcd), `iwd` (`iwctl`) or NetworkManager.
- **Desktops:** KDE Plasma 6, Xfce. **Window managers:** sway, Hyprland, river. **Login:** SDDM.
- **Audio:** PipeWire + WirePlumber.
- **Browsers:** Firefox, LibreWolf, Zen, Floorp, Waterfox, Chromium, Chrome, Brave. Binary or compiled where a source build exists (LibreWolf and Chromium are always compiled; Zen, Floorp, Waterfox, Chrome and Brave are binary only).
- **GPU drivers:** auto-detect, AMD, Intel, NVIDIA, nouveau.
- **Extras:** `xone` (Xbox controller / headset driver, best effort), any extra ports.
- **Accounts:** root password (set / ask / locked), a regular user with sudo.
- **Auto-skip:** a failing non-critical command is skipped and listed at the end. Disk, filesystem and encryption commands always abort.

## Requirements

- A UEFI machine (BIOS/legacy is not supported).
- Internet access during the install.
- An x86_64 Arch Linux ISO.
- Lots of time: everything outside the core set is compiled from source.

## Usage

Boot the Arch ISO in UEFI mode, then:

```
# check that you booted UEFI (the directory must exist)
ls /sys/firmware/efi

# Wi-Fi if needed
iwctl

# dependencies
pacman -Sy --needed git dialog

git clone https://github.com/zeylorya/crux-forge
cd crux-forge

./configure     # the TUI, writes crux.conf
./install       # runs the installation
```

When it finishes, exit, unmount and reboot. If something fails after the disks were set up, fix the cause and resume inside the new system with:

```
./install --chroot
```

You can also copy `crux.conf.example` to `crux.conf`, edit it and set `I_HAVE_READ_AND_EDITED_THE_CONFIG_PROPERLY=true`.

## Updating the kernel

The ports system does not update the kernel. To build a new one, unpack the source into `/usr/src`, copy the old `.config` to it, run `make olddefconfig`, then `make -j"$(nproc)" && make modules_install`, copy `arch/x86/boot/bzImage` to `/boot/vmlinuz-<version>`, regenerate the initramfs with `dracut` and re-run `grub-mkconfig -o /boot/grub/grub.cfg`.

## Third-party ports

Desktops, window managers, PipeWire, NetworkManager and most browsers are not in the official CRUX ports. They come from community collections (contrib, kde-plasma-6, xfce4, elogind, poq, pitillo, alan). These are not supported by the CRUX team and may lag or break. Zen, Floorp, Waterfox and xone have no port at all: they use upstream binaries or a best-effort build.

## Disclaimer

The installer wipes the disk you select. There is no warranty. Read `crux.conf` before running `./install`.

## License

MIT, inherited from gentoo-install. See `LICENSE`.
