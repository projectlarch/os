#!/bin/bash
# scripts/setup-chroot.sh — runs INSIDE the base rootfs (system stage 4)
# Called by system/build.sh as: chroot work/rootfs /setup-chroot.sh, after the
# builder's dnf installed config/packages.list and the kmods into it.
# Configures the BASE every desktop image is copied from: locale, identity
# placeholders, the default user, shared services. Desktop-specific setup lives
# in system/desktops/<desktop>/ (scripts/setup-desktop.sh, stage 7).

set -euo pipefail

log() { echo "  [chroot] $*"; }

# ── Locale & timezone ────────────────────────────────────────────────────────
# glibc-all-langpacks ships every locale precompiled (locale-archive), so any
# language and region format is selectable in GNOME Settings.
log "Configuring locale and timezone"
echo "LANG=en_US.UTF-8" > /etc/locale.conf
ln -sf ../usr/share/zoneinfo/UTC /etc/localtime
LC_ALL=en_US.UTF-8 locale >/dev/null 2>&1 \
    || { echo "ERROR: en_US.UTF-8 is not available (glibc-all-langpacks)" >&2; exit 1; }

# ── Hostname & hosts ─────────────────────────────────────────────────────────
echo "larchos" > /etc/hostname
cat > /etc/hosts <<'EOF'
127.0.0.1   localhost
127.0.1.1   larchos
::1         localhost ip6-localhost ip6-loopback
EOF

# ── No SELinux ───────────────────────────────────────────────────────────────
# No policy is installed (the squashfs carries no labels). Without a config
# file SELinux simply stays off; SELINUX=disabled would instead make systemd
# write to the kernel's removed runtime-disable switch (a kernel error at boot).
rm -f /etc/selinux/config

# ── PAM ──────────────────────────────────────────────────────────────────────
# Fedora generates /etc/pam.d/system-auth & co. with authselect; "local" is the
# plain-files profile (no sssd). with-mdns4 puts nss-mdns in nsswitch's hosts
# line, so <name>.local resolves: CUPS reaches AirPrint/shared printers by the
# mDNS hostname Avahi resolves them to (as Fedora Workstation does).
log "Selecting the authselect 'local' profile"
authselect select local with-mdns4 --force >/dev/null
[ -e /etc/pam.d/system-auth ] || { echo "ERROR: no /etc/pam.d/system-auth" >&2; exit 1; }
grep -q '^hosts:.*mdns4_minimal' /etc/authselect/nsswitch.conf \
    || { echo "ERROR: nss-mdns missing from nsswitch.conf" >&2; exit 1; }

# ── Nothing but the accounts written to /etc's overlay ───────────────────────
# /etc's overlay layer on LARCHCONF is meant for the account files only.
# authselect-apply-changes would regenerate PAM, nsswitch and dconf files into
# it at boot; ldconfig and systemd-hwdb-update (ConditionNeedsUpdate=/etc,
# once after each update) would copy ld.so.cache and the 14M udev/hwdb.bin
# into it — the image already carries all of them, up to date.
systemctl mask authselect-apply-changes.service ldconfig.service systemd-hwdb-update.service

# ── User setup ───────────────────────────────────────────────────────────────
log "Creating default user 'larch'"
# The UID-1000 placeholder the installer turns into the real user.
id larch >/dev/null 2>&1 || useradd -m -s /bin/bash -c "Larch User" larch
echo "larch:larch" | chpasswd 2>/dev/null
# No sudo on larch-os, and the user is deliberately NOT in `wheel`: that group
# is polkit's admin identity on Fedora, so membership would let privileged
# polkit actions be authorized with the user's own password.
usermod -aG audio,video,input larch

# ── Systemd services ─────────────────────────────────────────────────────────
# The packages' scriptlets applied Fedora's presets; set exactly what larch runs.
log "Enabling systemd services"
# (The NVIDIA services are the nvidia layer's: system/drivers/nvidia/setup.sh.)
systemctl enable NetworkManager bluetooth cups.socket cups-browsed avahi-daemon chronyd switcheroo-control
systemctl set-default graphical.target
# systemd-oomd: Fedora's userspace OOM killer — masked, the kernel's OOM
# killer is enough (swap is only zram, rootfs-overlay/etc/systemd/zram-generator.conf).
systemctl disable systemd-oomd.service systemd-oomd.socket 2>/dev/null || true
systemctl mask systemd-oomd.service systemd-oomd.socket
systemctl --global enable pipewire.socket pipewire-pulse.socket wireplumber 2>/dev/null || true
# Podman's user unit: when a user's systemd starts (their first login), it
# starts every container of theirs with restart policy always/unless-stopped
# (`podman start --all --filter should-start-on-boot=true`), and stops them when
# it ends (last logout). Quadlets in ~/.config/containers/systemd work too
# (podman-user-generator).
# podman.socket: each user's Docker-compatible API socket
# ($XDG_RUNTIME_DIR/podman/podman.sock, `podman system service` started on
# demand) for docker-compose & co.; DOCKER_HOST points at it
# (rootfs-overlay: etc/environment.d/60-larch-docker.conf, etc/profile.d/larch-docker.sh).
systemctl --global enable podman-restart.service podman.socket
[ -L /etc/systemd/user/default.target.wants/podman-restart.service ] \
    || { echo "ERROR: podman-restart.service not enabled for users" >&2; exit 1; }
[ -L /etc/systemd/user/sockets.target.wants/podman.socket ] \
    || { echo "ERROR: podman.socket not enabled for users" >&2; exit 1; }

# ── Boot splash (Plymouth + firmware BGRT logo) ──────────────────────────────
log "Configuring Plymouth boot splash (bgrt theme)"
plymouth-set-default-theme bgrt
if [ -d /usr/share/plymouth/themes ]; then
    for _theme in /usr/share/plymouth/themes/*; do
        case "$(basename "$_theme")" in
            bgrt|spinner|text|details|default.plymouth) : ;;
            *) rm -rf "$_theme" ;;
        esac
    done
fi

# ── NetworkManager ───────────────────────────────────────────────────────────
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/00-larch.conf <<'EOF'
[main]
plugins=keyfile
dhcp=internal

[keyfile]
# Saved connections (Wi-Fi passwords) persist on LARCHCONF's /var/lib, not in
# /etc's overlay.
path=/var/lib/NetworkManager/system-connections

[device]
wifi.scan-rand-mac-address=yes
EOF

# ── Avahi: don't publish resolv.conf's DNS servers ───────────────────────────
# On by default, it makes avahi read /etc/resolv.conf at start, which on larch
# is a symlink into /run/NetworkManager that doesn't exist yet then: two errors
# at every boot. larch has no reason to announce its DNS servers over mDNS.
sed -i -e '/^enable-chroot=/d' \
       -e 's/^#\?publish-resolv-conf-dns-servers=.*/publish-resolv-conf-dns-servers=no/' \
       /etc/avahi/avahi-daemon.conf
grep -q '^publish-resolv-conf-dns-servers=no' /etc/avahi/avahi-daemon.conf

# ── Read-only root: mount points must ship in the image ──────────────────────
mkdir -p /conf /media /var/tmp

# ── Busybox applets as commands ──────────────────────────────────────────────
# Fedora's busybox (there for the initramfs builds) links none of its applets.
# These harmless user tools get a command where no package provides one; a
# package that ships one later (here or in a layer) replaces the link. Never
# applets that manage users or packages, configure the network, run servers,
# cron, an init or a shell (see CLAUDE.md's design principles).
BUSYBOX_LINKS="clear reset resize ttysize script scriptreplay
    vi ed patch strings xxd hd hexedit tree dos2unix unix2dos uuencode uudecode
    ascii ts time usleep fsync
    unzip ar lzma unlzma lzcat lzop lzopcat unlzop uncompress
    bc dc sha3sum ipcalc
    wget nc nslookup whois traceroute traceroute6 telnet tftp ftpget ftpput ssl_client
    lsof lsscsi iostat mpstat nmeter powertop netstat getfattr setfattr fatattr
    hostname dnsdomainname"
log "Linking busybox applets"
BB_APPLETS=$(busybox --list)
for _a in $BUSYBOX_LINKS; do
    printf '%s\n' "$BB_APPLETS" | grep -qx "$_a" \
        || { echo "ERROR: busybox has no '$_a' applet (BUSYBOX_LINKS)" >&2; exit 1; }
    [ -e "/usr/bin/$_a" ] || [ -L "/usr/bin/$_a" ] || ln -s busybox "/usr/bin/$_a"
done

# ── Lock root ────────────────────────────────────────────────────────────────
passwd -l root >/dev/null

# ── iwlwifi firmware the kernel can't load ───────────────────────────────────
# Done here in the base (not in clean-rootfs.sh) so the installer and updater
# initramfs, which take firmware from the base, get the trimmed set too.
# linux-firmware ships several API versions per Intel Wi-Fi chip; iwlwifi
# loads the highest one <= its own maximum, so only that one stays per chip.
# The maxima come from this kernel's modules (modinfo). Fedora compresses
# firmware (.ucode.xz): names are compared without the compression suffix.
FW=/usr/lib/firmware
IWL=$FW/intel/iwlwifi
[ -d "$IWL" ] || IWL=$FW
IWL_REQ=$(find /usr/lib/modules -path '*/iwlwifi/*' -name '*.ko*' \
    -exec modinfo -F firmware {} \; 2>/dev/null | grep '^iwlwifi-' | sort -u || true)
if [ -n "$IWL_REQ" ] && ls "$IWL"/iwlwifi-* >/dev/null 2>&1; then
    log "Trimming iwlwifi firmware to what the kernel loads"
    printf '%s\n' "$IWL_REQ" > /tmp/iwl-req
    # shellcheck disable=SC2016
    IWL_DROP=$(ls "$IWL" | grep '^iwlwifi-' | sed -E 's/\.(zst|xz)$//' | awk '
        NR == FNR {
            if (match($0, /-[0-9]+\.ucode$/)) {
                fam = substr($0, 1, RSTART - 1); v = substr($0, RSTART + 1) + 0
                if (v > max[fam]) max[fam] = v
                if (v > gmax) gmax = v
            }
            if ($0 ~ /-c[0-9]+\.ucode$/) creq = 1
            next
        }
        /-[0-9]+\.ucode$/ {
            match($0, /-[0-9]+\.ucode$/)
            fam = substr($0, 1, RSTART - 1); v = substr($0, RSTART + 1) + 0
            lim = (fam in max) ? max[fam] : gmax
            if (v <= lim && v > best[fam]) { best[fam] = v; bestf[fam] = $0 }
            all[$0] = 1; next
        }
        /-c[0-9]+\.ucode$/ { if (!creq) print }
        END {
            for (f in all) {
                match(f, /-[0-9]+\.ucode$/); fam = substr(f, 1, RSTART - 1)
                if (bestf[fam] != f) print f
            }
        }' /tmp/iwl-req - || true)
    for f in $IWL_DROP; do rm -f "$IWL/$f" "$IWL/$f.xz" "$IWL/$f.zst"; done
    rm -f /tmp/iwl-req
fi
find "$FW" -xtype l -delete

log "chroot configuration complete"
