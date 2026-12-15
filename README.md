# larch-os

A minimal, **immutable** Linux desktop. The whole operating system ships as a single
read-only image: you can't break it, and every reboot returns the system files to a
known-good state. You get a clean GNOME (Wayland) desktop, and you install apps as
AppImages with [Sawmill](https://github.com/projectlarch/sawmill), the built-in app store.
Your files and
settings live in `/home` and are kept separate from the OS.

It is built from Fedora packages and is intentionally simple: automatic (DHCP)
networking, no package manager to fiddle with, no options to get lost in.

---

> ## ⚠️ Read this before installing
>
> - **The installer ERASES the entire target disk.** Every existing partition, OS,
>   and file on the disk you pick is destroyed. There is no dual-boot and no "install
>   alongside." Back up anything you care about first, and double-check which disk you
>   select.
>
> - **The installer needs an internet connection.** The installer ISO carries no copy of
>   the system: it downloads the latest Larch OS release during installation (about
>   1–2 GB), over a network cable or Wi-Fi.
>
> - **Updates are still young.** The boot menu's **Manage LARCH → Update LARCH** replaces the
>   system and keeps your settings and `/home`, but the format still changes between
>   releases. Keep backups. Systems installed before the current disk layout need one
>   full reinstall, which **wipes the disk — including your `/home`.**
>
> - **UEFI only.** The machine must boot in UEFI mode. Legacy BIOS is not supported.

---

## What you get

- A read-only OS image (SquashFS) — system files can't be modified and reset on reboot.
- GNOME Shell on Wayland, with Files and Sawmill.
- NVIDIA's driver built in, alongside the open Intel and AMD drivers.
- Sawmill, the app manager: install and update AppImages from GitHub, GitLab and Codeberg.
- A persistent home directory on its own partition.
- A locked-down, zero-decision setup: user accounts managed only from the boot menu, DHCP networking, no root login,
  no SSH, no package manager.

## Requirements

| | Minimum | Recommended |
|---|---|---|
| Firmware | **UEFI** (Secure Boot off — see below) | UEFI |
| CPU | 64-bit x86 (x86-64) | x86-64 with KVM |
| RAM | 2 GB | 4 GB+ |
| Disk | 12 GB | 30 GB+ |
| Network | Cable or Wi-Fi (WPA2/WPA3 or open) for installing and updating | |
| GPU | Anything with a basic framebuffer | Intel / AMD / virtio (Mesa) |

**Secure Boot:** the boot images are not signed, so if your machine has Secure Boot
enabled you'll need to **disable it in firmware settings** before installing and booting.

## 1. Download

Grab the installer ISO from the newest `installer-v*` release on the
[**Releases**](https://github.com/projectlarch/os/releases) page:

- `larch-installer.iso` and its checksum `larch-installer.iso.sha256`

(The `v*` releases are the system itself — the installer and the updater download
those for you.) Verify the download before writing it:

```bash
sha256sum -c larch-installer.iso.sha256
# larch-installer.iso: OK
```

## 2. Write it to a USB stick

This **erases the USB stick.** Replace `/dev/sdX` with your stick's device
(check carefully with `lsblk` — picking the wrong device destroys data):

```bash
sudo dd if=larch-installer.iso of=/dev/sdX bs=4M status=progress oflag=sync
```

Prefer a graphical tool? **GNOME Disks** ("Restore Disk Image…") or
[**balenaEtcher**](https://etcher.balena.io/) work just as well. A USB stick of 1 GB or
larger is plenty.

## 3. Install

1. Plug in the USB stick and boot the machine from it (open the firmware boot menu —
   often <kbd>F12</kbd>, <kbd>F11</kbd>, <kbd>F9</kbd>, or <kbd>Esc</kbd> — and choose
   the USB entry, in **UEFI** mode).
2. A short boot menu appears for 3 seconds, then larch-os boots **straight into the
   installer** — there is no live desktop to explore.
3. The installer asks for:

   | Prompt | What it's for |
   |---|---|
   | **Full name** | Your display name; the username is derived from it (`Jane Doe` → `janedoe`) |
   | **Password** | Password for your single user account |
   | **Wi-Fi network** | Only if no network cable is plugged in; the Wi-Fi password is not stored |
   | **Version** | e.g. `larch-v0.1.5`, `larch-v0.1.4` — the newest release is preselected |
   | **Target disk** | The disk to install onto — **this disk is wiped** |

   The computer's name is derived too: `<username>-<brand>-<device type>`, e.g.
   `janedoe-lenovo-laptop`. The installer goes online and lists the Larch OS releases
   *before* asking for the disk, so without a network nothing is erased.

4. Review the summary and confirm. The installer then **erases the target disk**,
   creates its layout, downloads the system, and verifies it.
5. When it finishes, remove the USB stick and reboot. You'll land at the GNOME login
   screen.

> The disk is split into four partitions: a boot partition (bootloader and kernel), a
> system partition holding the OS image, a small config partition for system settings
> (Wi-Fi, Bluetooth, printers, your account, logs), and a large partition for your
> `/home`. Keeping them separate is what lets updates replace the system without
> touching your files.

## 4. First boot & installing apps

Log in with the username and password you chose. To install software, open
**[Sawmill](https://github.com/projectlarch/sawmill)** — the app manager, in the dash and the
app grid. It finds, installs and updates [AppImages](https://appimage.org/) published on
GitHub, GitLab, Codeberg and other Gitea servers; the apps it installs land in
`~/.local/share/sawmill/` on your `/home` and appear in the app grid. Sawmill itself is
part of the OS image (`/opt/sawmill/Sawmill.AppImage`) and is updated with each system
release.

AppImages you download yourself work too — keep them anywhere in your home (e.g.
`~/Applications`), make them executable (Files → Properties → Executable as Program), and
run them.

## How it works (and what persists)

- **The OS is read-only.** System files come from a compressed image and cannot be
  changed. System settings (Wi-Fi, Bluetooth, printers, your password, logs) are kept
  on a separate config partition, layered over the image's defaults.
- **`/home` is persistent.** Your files, settings, and apps (AppImages) live on a separate
  partition and survive reboots.
- **There is no package manager** in the running system, and no root login. You shape
  your environment entirely through apps (Sawmill) and your home directory.

This is by design: it makes the system predictable and very hard to break.

## Updating

Hold a key (e.g. Space) while the computer starts to show the boot menu, pick
**Manage LARCH**, then **Update LARCH**. The updater gets online (cable, or it asks for a Wi-Fi network) and lists the last five Larch OS
releases — `larch-v0.1.5`, `larch-v0.1.4`, … — and installs the one you choose: the new system is downloaded
and verified first, then swapped in. Your settings, apps and `/home` are kept, and the disk
is not repartitioned.

If an update is interrupted, the system may not start until you pick **Manage LARCH →
Update LARCH** again and finish it. Keep backups anyway: the update format is still young.

## Managing Larch OS

The boot menu's **Manage LARCH** entry opens a menu with:

- **Update LARCH** — the update described above.
- **Manage users** — add a user (full name and password; the username is derived from the
  name, as at install), or delete one: it asks for that user's password, then whether to
  delete their home folder and everything in it. Any user can be deleted, except the last
  one.
- **Reset LARCH OS** — returns the system settings to how they were right after
  installation: Wi-Fi networks, Bluetooth devices, printers, time zone and language
  settings and logs are removed. The user accounts and their
  passwords, the computer's name and everything in `/home` are kept.
- **Boot into EFI setup** — restarts into the computer's firmware setup.

## Limitations (by design)

- **Users are managed from the boot menu only.** GNOME Settings can't add or remove users;
  use **Manage LARCH → Manage users**.
- **Networking is automatic (DHCP) only.** There's no network configuration UI.
- **Apps via Sawmill (AppImages) only.** No `dnf`, no system package manager, no Flatpak.
- **Updates need a network** — there is no offline update.

## Roadmap

- **Rollback** — keep the previous system image and boot it if an update misbehaves.
- Signed boot images for Secure Boot support.

## Build it yourself

larch-os is built reproducibly inside a privileged Docker container — no host build
tools required beyond Docker. There are two builds, in their own directories:

```bash
./docker-build.sh system      # system/    → output/system/ (system.squashfs, vmlinuz, sys.initramfs, updater.initramfs, SHA256SUMS)
./docker-build.sh installer   # installer/ → output/larch-installer.iso
./test-qemu.sh --local        # try the installer in QEMU, installing the local system build
```

Releases are produced by GitHub Actions: `v*` tags publish the system files,
`installer-v*` tags publish the installer ISO. For the build
internals and contributor notes, see [`CLAUDE.md`](CLAUDE.md).
