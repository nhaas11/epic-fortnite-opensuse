# Fortnite on openSUSE Tumbleweed (official Epic Games Launcher)

A script that sets up openSUSE Tumbleweed to run Fortnite with the **official Epic Games Launcher** (the Linux
AppImage) and its Easy Anti-Cheat. It automates the steps of a community guide, checks each one first, says
what it will change and asks before doing it; the changes it makes can be undone.

Not affiliated with Epic Games. It doesn't bypass or modify the anti-cheat: it sets up what Easy Anti-Cheat
asks for (Secure Boot, kernel hardening parameters) and works around a few Linux packaging issues.

## Requirements

- openSUSE Tumbleweed with the **systemd-boot** boot loader (the kernel-parameter step is written for it)
- a UEFI computer that can boot with **Secure Boot** on (Easy Anti-Cheat requires it)
- the Epic Games Launcher AppImage (from Epic)

## Use

```sh
chmod +x epic-fortnite-setup.sh
./epic-fortnite-setup.sh status            # what is done, with a check mark per item
./epic-fortnite-setup.sh all ~/Downloads/EpicGamesLauncher-x86_64.AppImage
```

Run it as your own user; it asks for your sudo password where it needs it. `all` runs every step with a pause
in between; each step can also be run on its own:

| Command | What it does |
|---|---|
| `libs` | Installs what the AppImage needs from the system: `libatomic1`, `libfuse2` ("error while loading shared libraries: libatomic.so.1"). |
| `secureboot` | Checks Secure Boot, and that the computer boots through shim and its graphics driver is signed; offers to restart into the firmware settings to turn Secure Boot on. |
| `certs` | Installs `ca-certificates-steamtricks`, so the launcher's chat works. |
| `launcher` | Starts the launcher with `OPENSSL_CONF=/dev/null`, so it lets you install Fortnite, then runs `menu`. |
| `menu` | Adds an "Epic Games Launcher" menu entry that starts it with `OPENSSL_CONF=/dev/null` **every time**: without it, parts of the launcher don't work, among them updating itself. Offers to fix other menu entries that start the AppImage without it. |
| `eac` | "Easy anti cheat installation failed with 2": sets SELinux to permissive while you start the game once, then back to enforcing (also on Ctrl+C). Skipped when there is no SELinux. |
| `params` | Adds the kernel parameters Easy Anti-Cheat looks for (`lockdown=integrity iommu.passthrough=0 intel_iommu=on` or `amd_iommu=on`, `sysctl.kernel.kexec_load_disabled=1`) in `/etc/kernel/cmdline.d/90-epic-eac.conf`, then reboot. |
| `controller` | Controllers: sets aside the `libxkbcommon.so.0` that Epic ships in its GE-Proton, so the system's is used. That looks like a packaging problem in Epic's GE-Proton and isn't specific to Tumbleweed. When everything is green, it offers to start the launcher. |
| `undo-params`, `undo-controller`, `undo-menu` | Undo those. |

## Read this first

- **`lockdown=integrity`** lets the kernel load only signed modules and turns off hibernation. The script checks
  each graphics card: AMD, Intel and nouveau drivers are part of the kernel; openSUSE's signed NVIDIA driver
  (`nvidia-open-driver-G06-signed`) is trusted; an unsigned NVIDIA driver won't load after the reboot.
- A **boot failure** after adding kernel parameters is possible. Pick an older entry or snapshot in the boot menu,
  then run `./epic-fortnite-setup.sh undo-params`.
- **Secure Boot**: if the computer won't boot with it on, turn it off again in the same firmware menu.
- Start the launcher from its menu entry (or with `OPENSSL_CONF=/dev/null` in front), not by double-clicking the
  AppImage: otherwise it can't update itself. If it fails to update anyway, download the AppImage again.
- When Epic updates GE-Proton, run `controller` again.

## Credits

Based on the community guide [Fortnite Tumbleweed guide](https://www.reddit.com/r/openSUSE/comments/1ybe8h5/fortnite_tumbleweed_guide/)
on r/openSUSE, by the openSUSE player who worked these steps out with the official launcher. This script adds
checks, the Secure Boot requirement, GPU detection and undo.

License: GPL-3.0-or-later.
