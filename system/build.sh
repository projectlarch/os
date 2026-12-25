#!/bin/bash
# system/build.sh — build the Larch OS system release (runs inside the builder)
#
# A release's OS root is one squashfs image holding everything: the base
# (kernel, drivers, shared services), every driver (system/drivers/<driver>/:
# nvidia) and the desktop (system/desktop/: GNOME). Published as these files
# in $LARCH_OUTPUT_DIR/system/ (default output/system/):
#
#   system.squashfs         the OS root
#   vmlinuz                 Fedora's kernel
#   sys.initramfs           boots the system: mounts the image as the root, /etc, /var
#   updater.initramfs       the "Manage LARCH" boot entry
#   BOOTX64.EFI, loader.tar systemd-boot and its configuration
#   SHA256SUMS
#
# Every package is installed by the BUILDER's dnf (--installroot, the builder's
# Fedora + RPM Fusion repositories, weak dependencies off, no docs), so the
# rootfs never contains a package manager to remove. Out-of-tree kernel modules
# (NVIDIA, Broadcom wl) are compiled by akmods in the builder too, against the
# rootfs's kernel, and installed as kmod RPMs: no compiler enters the image.
# The package databases stay in the build trees and are left out of the
# squashfs (config/squashfs.exclude).
#
# Stages:
#   1. check-deps        — verify build tools
#   2. bootstrap         — Fedora's filesystem + generic-release into work/rootfs
#   3. base-overlay      — merge rootfs-overlay/, the latest Sawmill AppImage and
#                          docker-compose (GitHub releases)
#   4. base-configure    — packages.list, the base's kmods (akmods), scripts/setup-chroot.sh
#   5. image             — copy the base to work/image, add each driver (its
#                          kmods, packages, setup.sh) and the desktop (its
#                          packages, setup.sh), the overlays, then strip it
#                          (remove.list, orphans, remove-files.list,
#                          scripts/clean-rootfs.sh), checking that no library
#                          anything still links was removed
#   6. make-squashfs     — version stamps, system.squashfs
#   7. sys-initramfs     — sys.initramfs (from the base)
#   8. updater-initramfs — updater.initramfs (from the base)
#   9. release-files     — vmlinuz, BOOTX64.EFI, loader.tar, SHA256SUMS
#
# work/rootfs is never stripped or given the drivers and the desktop (stage 5
# works on a copy), so stage 5 can be re-run at will. The installer build
# needs only work/rootfs: stages 1-4.
#
# Run via the container (see docker-build.sh):
#   ./docker-build.sh system                      # all stages
#   ./docker-build.sh system --stage 5            # from stage 5 on
#   ./docker-build.sh system --only 7             # exactly one stage
#   ./docker-build.sh system --to 4               # just the base (for the installer)

set -euo pipefail

SYSTEM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SYSTEM_DIR")"
WORK_DIR="$ROOT_DIR/work"
ROOTFS_DIR="$WORK_DIR/rootfs"            # the base; build-lib.sh takes tools/modules from it
IMAGE_DIR="$WORK_DIR/image"              # the full, stripped system (stage 5) → system.squashfs
DESKTOP_DIR="$SYSTEM_DIR/desktop"
OUT_DIR="${LARCH_OUTPUT_DIR:-$ROOT_DIR/output}/system"
LARCH_VERSION="${LARCH_VERSION:-dev-$(date -u +%Y%m%d%H%M)}"

# shellcheck source=../shared/build-lib.sh
. "$ROOT_DIR/shared/build-lib.sh"
# ETC_LINKS/ETC_DEFAULTS (stage 5).
# shellcheck source=../shared/lib/conf.sh
. "$ROOT_DIR/shared/lib/conf.sh"
# SYS_IMAGE (the image's file name).
# shellcheck source=../shared/lib/sys.sh
. "$ROOT_DIR/shared/lib/sys.sh"

FEDORA_RELEASE="$(list_entries "$SYSTEM_DIR/config/fedora-release" | head -1)"
[[ "$FEDORA_RELEASE" =~ ^[0-9]+$ ]] || die "config/fedora-release must be a Fedora release number"
KMOD_DIR="$WORK_DIR/kmods"               # kmod RPMs akmods built for the base's kernel
DNF_CACHE="$WORK_DIR/dnf-cache"

# Drivers: every system/drivers/<driver>/, all of them in the image.
DRIVERS=$(cd "$SYSTEM_DIR/drivers" 2>/dev/null && ls -d -- */ 2>/dev/null | tr -d / | tr '\n' ' ' || true)
DRIVERS=${DRIVERS% }
[ -f "$DESKTOP_DIR/packages.list" ] || die "No system/desktop/packages.list"

BUILD_NAME="system"
END_STAGE=9
parse_stage_args "$@"

[ "$(id -u)" -eq 0 ] || die "Must run as root inside the privileged builder (chroot, mounts, …) — use ./docker-build.sh"
mkdir -p "$WORK_DIR" "$OUT_DIR"
info "Fedora $FEDORA_RELEASE; drivers: ${DRIVERS:-none}"

# dnf_root <root> <dnf args…>: the builder's dnf acting on <root>. Weak
# dependencies (Recommends) are never installed and docs never extracted; the
# image gets exactly the listed packages and what they require.
dnf_root() {
    local root="$1"; shift
    dnf -y -q --installroot="$root" --releasever="$FEDORA_RELEASE" --use-host-config \
        --setopt=install_weak_deps=False --setopt=tsflags=nodocs \
        --setopt=keepcache=True --setopt=cachedir="$DNF_CACHE" "$@"
}

# chroot_run <root> <script> [file…]: copy <script> and the files into <root>
# (each as /<its basename>, or /<name> for "path:name") and run it there.
chroot_run() {
    local root="$1" script="$2" dep; shift 2
    install -m 755 "$script" "$root/$(basename "$script")"
    for dep in "$@"; do
        if [[ "$dep" == *:* ]]; then cp "${dep%%:*}" "$root/${dep#*:}"
        else cp "$dep" "$root/$(basename "$dep")"; fi
    done
    chroot "$root" "/$(basename "$script")"
}

mount_chroot_pseudofs() {
    local root="$1"
    info "Mounting proc/sys/dev inside $root"
    mkdir -p "$root"/{proc,sys,dev}
    mount --bind /proc "$root/proc"
    mount --bind /sys  "$root/sys"
    # /dev must be bound recursively: under rootless Podman the container's
    # /dev is a tmpfs of placeholder files with each device node bind-mounted
    # over its placeholder, which a plain --bind would skip. rslave keeps the
    # recursive unmount below from propagating back.
    mount --rbind /dev "$root/dev"
    mount --make-rslave "$root/dev"
    CHROOT_MOUNTED="$root"
}

umount_chroot_pseudofs() {
    local root="${1:-${CHROOT_MOUNTED:-}}" m
    [ -n "$root" ] || return 0
    # Lazy and recursive, never -f: MNT_FORCE needs CAP_SYS_ADMIN in the
    # initial user namespace, so under rootless Podman `umount -f` fails and
    # leaves the mount behind (the next rsync then walks a live /sys). A mount
    # that survives is fatal rather than silently copied.
    for m in dev sys proc; do
        umount -Rl "$root/$m" 2>/dev/null || true
    done
    for m in dev sys proc; do
        if mountpoint -q "$root/$m"; then
            echo "ERROR: could not unmount $root/$m" >&2; exit 1
        fi
    done
    CHROOT_MOUNTED=""
}

cleanup() { umount_chroot_pseudofs; }
trap cleanup EXIT

require_rootfs() {
    [ -d "$ROOTFS_DIR/usr" ] || die "Larch OS base rootfs not found — run system stages 2-4 first"
}
require_image() {
    [ -d "$IMAGE_DIR/usr" ] || die "No system image tree (work/image) — run system stage 5 first"
}

# merged_list <list>: a list file for the strip, the base's config/<list>
# plus each driver's and the desktop's.
merged_list() {
    local name="$1" out="$WORK_DIR/lists/$1" d
    mkdir -p "$WORK_DIR/lists"
    cat "$SYSTEM_DIR/config/$name" > "$out"
    for d in "$SYSTEM_DIR"/drivers/* "$DESKTOP_DIR"; do
        if [ -f "$d/$name" ]; then cat "$d/$name" >> "$out"; fi
    done
    echo "$out"
}

# copy_resolv <root>: the builder's resolv.conf for package scriptlets and
# chrooted steps that need the network, without following the image's symlink.
copy_resolv() {
    rm -f "$1/etc/resolv.conf"
    cp /etc/resolv.conf "$1/etc/resolv.conf"
}

# ── Release assets from GitHub ───────────────────────────────────────────────
# github_asset <name> <repo> <asset>: the latest release's <asset> of <repo>,
# verified against the sha256 digest GitHub's API publishes and cached in
# work/<name>/<tag>/, so a re-run only checks the tag. Sets GH_TAG and GH_DIR
# (the directory holding <asset>).
github_asset() {
    local name=$1 repo=$2 asset=$3 json sum auth=()
    [ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
    json=$(curl -fsSL ${auth[@]+"${auth[@]}"} -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$repo/releases/latest") \
        || die "Cannot read $repo's latest release from GitHub's API"
    GH_TAG=$(printf '%s\n' "$json" | sed -n 's/^  "tag_name": *"\([^"]*\)".*/\1/p' | head -1)
    # The asset objects list "name" before "digest"; take the digest that
    # follows our asset's name.
    sum=$(printf '%s\n' "$json" | awk -v a="$asset" '
        /"name":/   { hit = index($0, "\"" a "\"") > 0 }
        /"digest":/ && hit { sub(/.*"sha256:/, ""); sub(/".*/, ""); print; exit }')
    [ -n "$GH_TAG" ] || die "No tag_name in $repo's latest release"
    [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "$repo $GH_TAG has no sha256 digest for $asset"
    GH_DIR="$WORK_DIR/$name/$GH_TAG"
    if echo "$sum  $GH_DIR/$asset" | sha256sum -c --status 2>/dev/null; then
        info "$repo $GH_TAG already downloaded"
        return 0
    fi
    info "Downloading $repo $GH_TAG ($asset)"
    rm -rf "${WORK_DIR:?}/$name"; mkdir -p "$GH_DIR"
    curl -fsSL -o "$GH_DIR/$asset" \
        "https://github.com/$repo/releases/download/$GH_TAG/$asset" \
        || die "$repo $GH_TAG: download of $asset failed"
    echo "$sum  $GH_DIR/$asset" | sha256sum -c --status \
        || die "$repo $GH_TAG: $asset does not match its sha256 digest"
}

# ── Sawmill (the app manager) ────────────────────────────────────────────────
# install_sawmill <root>: the latest Sawmill release's x86_64 AppImage
# (github.com/projectlarch/sawmill) at /opt/sawmill/Sawmill.AppImage, its icon in
# hicolor; the launcher is rootfs-overlay/usr/share/applications/
# io.sawmill.Store.desktop.
SAWMILL_REPO=projectlarch/sawmill
SAWMILL_ASSET=Sawmill-x86_64.AppImage
install_sawmill() {
    local root=$1
    github_asset sawmill "$SAWMILL_REPO" "$SAWMILL_ASSET"
    if [ ! -f "$GH_DIR/io.sawmill.Store.png" ]; then
        curl -fsSL -o "$GH_DIR/io.sawmill.Store.png" \
            "https://raw.githubusercontent.com/$SAWMILL_REPO/$GH_TAG/client/data/icons/io.sawmill.Store.png" \
            || die "Sawmill $GH_TAG: icon download failed"
    fi
    install -D -m 0755 "$GH_DIR/$SAWMILL_ASSET" "$root/opt/sawmill/Sawmill.AppImage"
    printf '%s\n' "$GH_TAG" | install -m 0644 /dev/stdin "$root/opt/sawmill/version"
    install -D -m 0644 "$GH_DIR/io.sawmill.Store.png" \
        "$root/usr/share/icons/hicolor/512x512/apps/io.sawmill.Store.png"
}

# ── Docker Compose (for the rootless Podman socket) ──────────────────────────
# install_compose <root>: the latest docker/compose release's static
# linux-x86_64 binary at /usr/bin/docker-compose. It talks to each user's
# Podman API socket through DOCKER_HOST (rootfs-overlay/etc/environment.d/
# 60-larch-docker.conf); `docker compose` is podman's `compose`, which runs it.
COMPOSE_REPO=docker/compose
COMPOSE_ASSET=docker-compose-linux-x86_64
install_compose() {
    local root=$1
    github_asset docker-compose "$COMPOSE_REPO" "$COMPOSE_ASSET"
    install -D -m 0755 "$GH_DIR/$COMPOSE_ASSET" "$root/usr/bin/docker-compose"
}

# ── Out-of-tree kernel modules ───────────────────────────────────────────────
# build_kmod <akmod> <kver> <cache name> <rpm macros>: akmodsbuild of the
# akmod's source RPM for <kver>, in the builder (kernel-devel of exactly that
# version; akmodsbuild refuses root, so it runs as akmods' user), with
# <rpm macros> as its ~/.rpmmacros; the kmod RPMs land in work/kmods/<cache
# name> (KMOD_OUT). Rebuilt only when the kernel, the akmod or the macros
# changed.
build_kmod() {
    local ak=$1 kver=$2 cache=$3 macros=$4 name srpm stamp
    name=${ak#akmod-}
    srpm=$(readlink -f "/usr/src/akmods/$name-kmod.latest" 2>/dev/null || true)
    [ -f "$srpm" ] || die "No akmods source RPM for $ak (/usr/src/akmods/$name-kmod.latest)"
    stamp="$(basename "$srpm") $kver $macros"
    KMOD_OUT="$KMOD_DIR/$cache"
    if [ "$(cat "$KMOD_OUT/.built" 2>/dev/null)" != "$stamp" ]; then
        info "  akmodsbuild $(basename "$srpm") for $kver ($cache)"
        rm -rf "$KMOD_OUT" "$WORK_DIR/akmods-build"; mkdir -p "$KMOD_OUT" "$WORK_DIR/akmods-build"
        printf '%s\n' "$macros" > "$WORK_DIR/akmods-build/.rpmmacros"
        chown -R akmods: "$KMOD_OUT" "$WORK_DIR/akmods-build"
        (cd "$WORK_DIR/akmods-build" && runuser -u akmods -- env HOME="$WORK_DIR/akmods-build" \
            akmodsbuild --kernels "$kver" --outputdir "$KMOD_OUT" "$srpm") \
            > "$WORK_DIR/akmods-$cache.log" 2>&1 \
            || { tail -40 "$WORK_DIR/akmods-$cache.log" >&2; die "akmodsbuild failed for $cache"; }
        echo "$stamp" > "$KMOD_OUT/.built"
    else
        info "  kmod-$name for $kver already built ($cache, $(basename "$srpm"))"
    fi
    compgen -G "$KMOD_OUT/kmod-$name-$kver-*.x86_64.rpm" >/dev/null \
        || die "akmodsbuild left no kmod-$name-$kver RPM in $KMOD_OUT"
}

# kmod_setup <akmod…>: kernel-devel of the rootfs's kernel and the akmods
# (their source RPMs) in the builder.
kmod_setup() {
    dnf -y -q --setopt=install_weak_deps=False install "kernel-devel-$(rootfs_kver)" "$@"
    id akmods >/dev/null 2>&1 || useradd -r -M -d /var/cache/akmods akmods
    mkdir -p "$KMOD_DIR"
}

# install_kmods <root> <akmods.list>: build_kmod for each akmod, and the RPMs
# go into <root> in one transaction with the userspace packages that require
# them.
#
# AKMODS_MACROS: the rpm macros of these builds.
# _without_kmod_nvidia_detect: RPM Fusion's NVIDIA akmod picks the open or the
# closed kernel module by running lspci on the machine that builds it; the
# builder has no NVIDIA GPU, so it took the open one, which refuses every GPU
# before Turing (GTX 10xx and older got no driver). Without the detection the
# spec keeps the closed module: Maxwell through Ada. The open one (Turing on,
# the only one for Blackwell) is a variant (install_kmod_variants).
AKMODS_MACROS='%_without_kmod_nvidia_detect 1'
install_kmods() {
    local root=$1 list=$2 kver ak rest r f n
    local akmods=() pkgs=() rpms=() more=()
    kver=$(rootfs_kver)
    while read -r ak rest; do
        [ -n "$ak" ] || continue
        akmods+=("$ak"); read -r -a more <<< "$rest"; pkgs+=(${more[@]+"${more[@]}"})
    done < <(list_entries "$list")
    [ "${#akmods[@]}" -gt 0 ] || return 0
    info "Building kmods for kernel $kver (akmods, in the builder): ${akmods[*]}"
    kmod_setup "${akmods[@]}"
    for ak in "${akmods[@]}"; do
        build_kmod "$ak" "$kver" "${ak#akmod-}" "$AKMODS_MACROS"
        for r in "$KMOD_OUT"/kmod-"${ak#akmod-}"-"$kver"-*.x86_64.rpm; do rpms+=("$r"); done
    done
    dnf_root "$root" install "${rpms[@]}" ${pkgs[@]+"${pkgs[@]}"}
    chroot "$root" depmod -a "$kver"
    # Every module the kmod RPMs carry is in place.
    for r in "${rpms[@]}"; do
        n=0
        while read -r f; do
            case "$f" in *.ko|*.ko.*)
                [ -e "$root$f" ] || die "$(basename "$r"): $f is missing from the rootfs"
                n=$((n + 1)) ;;
            esac
        done < <(rpm -qlp "$r" 2>/dev/null)
        [ "$n" -gt 0 ] || die "$(basename "$r") carries no kernel module"
    done
}

# install_kmod_variants <root> <kmod-variants.list>: a second build of an
# akmod that install_kmods already installed, with other rpm macros (a line:
# <akmod> <variant> <rpm macro…>). Its modules can't go into the modules tree
# (same names: depmod would index one of the two), so they go to
# /usr/lib/larch/kmods/<kver>/<name>-<variant>/, laid out as under
# /usr/lib/modules/<kver>/; sys.initramfs bind-mounts each of its directories
# over the installed one when it picks the variant. That works only if both
# builds carry the same module files with the same dependencies, so the
# modules.dep/softdep of the installed build hold for the variant: checked
# here. Its akmod's kmodsrc list of the PCI IDs the open module can't drive,
# if it has one, goes beside it as <name>-<variant>.noopen-pciids.
install_kmod_variants() {
    local root=$1 list=$2 kver ak variant macros name dst x m rel f a b tarball
    kver=$(rootfs_kver)
    while read -r ak variant macros; do
        [ -n "$ak" ] || continue
        name=${ak#akmod-}
        info "Building the $variant variant of $ak for kernel $kver"
        kmod_setup "$ak"
        build_kmod "$ak" "$kver" "$name-$variant" "$macros"
        dst="$root/usr/lib/larch/kmods/$kver/$name-$variant"
        x="$WORK_DIR/kmod-variant"
        rm -rf "$dst" "$x"; mkdir -p "$dst" "$x"
        for f in "$KMOD_OUT"/kmod-"$name"-"$kver"-*.x86_64.rpm; do
            (cd "$x" && rpm2cpio "$f" | cpio -idm --quiet)
        done
        # kmodtool's RPMs say /lib/modules (the /usr/lib symlink's other side).
        f=$x/usr/lib/modules/$kver; [ -d "$f" ] || f=$x/lib/modules/$kver
        [ -d "$f" ] || die "$name-$variant: no modules for $kver in its RPM"
        cp -a "$f/." "$dst/"
        rm -rf "$x"
        # The same modules as the installed build, with the same dependencies.
        a=$(cd "$dst" && find . -name '*.ko*' -printf '%P\n' | sort)
        [ -n "$a" ] || die "$name-$variant carries no kernel module"
        b=$(cd "$root/usr/lib/modules/$kver" && for d in $(printf '%s\n' "$a" | xargs -n1 dirname | sort -u); do
                find "$d" -maxdepth 1 -name '*.ko*'; done | sort)
        [ "$a" = "$b" ] || die "$name-$variant: not the same modules as the installed $name (${a//$'\n'/ } / ${b//$'\n'/ })"
        # Its dependencies: no more than the installed one's (modules.dep loads
        # those); its softdeps: the installed one's, or declared in the
        # driver's modprobe.d (<pre/post: a,b> → "softdep <module> pre: a b").
        for rel in $a; do
            m=$(modinfo -F name "$dst/$rel")
            for f in $(modinfo -F depends "$dst/$rel" | tr ',' ' '); do
                case ",$(modinfo -F depends "$root/usr/lib/modules/$kver/$rel")," in *",$f,"*) ;;
                    *) die "$name-$variant: $m depends on $f, the installed one doesn't" ;; esac
            done
            x=$(modinfo -F softdep "$dst/$rel" | tr ',' ' ')
            [ -z "$x" ] || [ "$x" = "$(modinfo -F softdep "$root/usr/lib/modules/$kver/$rel" | tr ',' ' ')" ] \
                || grep -qsxF "softdep $m $x" "$(dirname "$list")"/rootfs-overlay/etc/modprobe.d/*.conf \
                || die "$name-$variant: $m has softdep '$x': add 'softdep $m $x' to $(dirname "$list")/rootfs-overlay/etc/modprobe.d/"
        done
        tarball=$(ls /usr/share/"$name"-kmod-*/"$name"-kmod-*.tar.xz 2>/dev/null | head -1)
        rm -f "$dst.noopen-pciids"
        if [ -n "$tarball" ] && tar -tJf "$tarball" supported-gpus/nvidia-kmod-noopen-pciids.txt >/dev/null 2>&1; then
            tar -xJOf "$tarball" supported-gpus/nvidia-kmod-noopen-pciids.txt \
                | tr 'A-F' 'a-f' | grep -E '^[0-9a-f]{4}:[0-9a-f]{4}$' > "$dst.noopen-pciids"
            info "  $(wc -l < "$dst.noopen-pciids") PCI IDs the open module can't drive"
        fi
    done < <(list_entries "$list")
}

# ── Shared-library guard ─────────────────────────────────────────────────────
# What a strip removes must not be a library anything left links.
# guard_record <root> <id> before stripping; guard_check <root> <id> after:
# every DT_NEEDED soname that resolved before must still resolve for each file
# still there (sonames already unresolved are optional plugins whose library
# Fedora leaves to another package; they don't count). Runs the builder's
# readelf over the rootfs, so the image needs no binutils.
guard_sonames_present() {
    (cd "$1" && find usr/lib usr/lib64 \( -type f -o -type l \) \( -name '*.so' -o -name '*.so.*' \) \
        -printf '%f\n' 2>/dev/null) | sort -u
}
guard_needed() {   # <soname> TAB <file> for every DT_NEEDED in <root>
    (cd "$1" && find usr/bin usr/sbin usr/lib usr/lib64 usr/libexec -type f \
        \( -perm -u+x -o -name '*.so*' \) -print0 2>/dev/null \
        | xargs -0 -r readelf -d 2>/dev/null \
        | awk '/^File: /{f=$2} /\(NEEDED\)/{gsub(/[][]/,"",$5); print $5 "\t" f}') \
        | sort -u || true
}
guard_record() {
    local root="$1" g="$WORK_DIR/libguard/$2"
    rm -rf "$g"; mkdir -p "$g"
    info "[$2] Recording shared-library dependencies"
    guard_needed "$root" > "$g/needed"
    cut -f1 "$g/needed" | sort -u > "$g/needed.sonames"
    guard_sonames_present "$root" > "$g/present.before"
    comm -23 "$g/needed.sonames" "$g/present.before" > "$g/missing.before"
}
# guard_report <dir> <root>: an error per soname in <dir>/broken that a file
# still in <root> needs; returns 1 if any.
guard_report() {
    local g="$1" root="$2" so users broken=0
    while IFS= read -r so; do
        [ -n "$so" ] || continue
        users=$(awk -F'\t' -v so="$so" '$1 == so {print $2}' "$g/needed" \
                | while read -r f; do if [ -e "$root/$f" ]; then echo "/$f"; fi; done \
                | head -3 | tr '\n' ' ' || true)
        [ -n "$users" ] || continue    # only files that were removed too needed it
        echo "ERROR: $so is missing but needed by: $users" >&2
        broken=1
    done < "$g/broken"
    return "$broken"
}
guard_check() {
    local root="$1" g="$WORK_DIR/libguard/$2"
    guard_sonames_present "$root" > "$g/present.after"
    comm -23 "$g/needed.sonames" "$g/present.after" | comm -23 - "$g/missing.before" > "$g/broken"
    guard_report "$g" "$root" \
        || die "[$2] The strip removed libraries the system needs (remove.list / orphans / remove-files.list)"
    info "[$2] Library guard: no needed shared library was removed"
}
# ── Strip, /etc links ────────────────────────────────────────────────────────
# strip_root <root> <id>: remove.list (rpm globs, `!` lines keep; the base's
# + each driver's + the desktop's), the orphans, then scripts/clean-rootfs.sh
# with remove-files.list (merged the same way) and the desktop's
# launcher.list; guarded. rpm -e --nodeps, no scriptlets: what depends on a
# removed build-time package keeps working without it (the guard checks that).
strip_root() {
    local root="$1" id="$2" pkg k p deps=()
    local patterns=() keeps=() purge=()
    info "[$id] Stripping"
    guard_record "$root" "$id"
    mapfile -t patterns < <(list_entries "$(merged_list remove.list)" | grep -v '^!' || true)
    mapfile -t keeps < <(list_entries "$(merged_list remove.list)" | sed -n 's/^!//p')
    while read -r pkg; do
        # shellcheck disable=SC2053  # unquoted on purpose: glob match
        for k in ${keeps[@]+"${keeps[@]}"}; do [[ $pkg == $k ]] && continue 2; done
        # shellcheck disable=SC2053
        for p in ${patterns[@]+"${patterns[@]}"}; do
            if [[ $pkg == $p ]]; then purge+=("$pkg"); break; fi
        done
    done < <(rpm --root "$root" -qa --qf '%{NAME}\n' | sort -u)
    if [ "${#purge[@]}" -gt 0 ]; then
        info "[$id] remove.list: ${purge[*]}"
        rpm --root "$root" -e --nodeps --noscripts --notriggers "${purge[@]}"
    fi
    # Orphans: what only the removed packages (or nothing) needed.
    info "[$id] Removing orphaned dependencies"
    dnf_root "$root" autoremove --setopt=tsflags=noscripts,nodocs || true
    deps=("$(merged_list remove-files.list):remove-files.list")
    if [ -f "$DESKTOP_DIR/launcher.list" ]; then deps+=("$DESKTOP_DIR/launcher.list:launcher.list"); fi
    chroot_run "$root" "$SYSTEM_DIR/scripts/clean-rootfs.sh" "${deps[@]}"
    guard_check "$root" "$id"
    # Root is mounted read-only, so NetworkManager can't rewrite
    # /etc/resolv.conf; point it at the file NM keeps in /run.
    rm -f "$root/etc/resolv.conf"
    ln -s ../run/NetworkManager/resolv.conf "$root/etc/resolv.conf"
}

# etc_links <root>: /etc's per-machine files become links to LARCHCONF
# (/conf/etc/<file>), so they stay out of /etc's overlay (accounts only); the
# image's own version is kept in ETC_DEFAULTS for mount_etc
# (shared/lib/conf.sh). Idempotent. A relative symlink (localtime → ../usr/share/zoneinfo/UTC) is stored with its
# absolute target, which resolves from /conf/etc too.
etc_links() {
    local root="$1" f t
    mkdir -p "$root/$ETC_DEFAULTS"
    for f in $ETC_LINKS; do
        [ "$(readlink "$root/etc/$f" 2>/dev/null)" = "/conf/etc/$f" ] && continue
        rm -rf "${root:?}/$ETC_DEFAULTS/$f"
        if [ -L "$root/etc/$f" ]; then
            t=$(readlink "$root/etc/$f")
            [ "${t#/}" != "$t" ] || t=$(realpath -m "/etc/$t")
            ln -s "$t" "$root/$ETC_DEFAULTS/$f"
            rm -f "$root/etc/$f"
        elif [ -e "$root/etc/$f" ]; then
            mv "$root/etc/$f" "$root/$ETC_DEFAULTS/$f"
        fi
        ln -s "/conf/etc/$f" "$root/etc/$f"
    done
    # The image is the root of every install as-is, so it carries no machine
    # identity: the installer writes LARCHCONF:/etc/machine-id, and an empty
    # default keeps systemd from treating a missing one as a first boot.
    # D-Bus's copy follows it.
    if [ ! -f "$root/$ETC_DEFAULTS/machine-id" ] || [ -s "$root/$ETC_DEFAULTS/machine-id" ]; then
        : > "$root/$ETC_DEFAULTS/machine-id"
    fi
    if [ "$(readlink "$root/var/lib/dbus/machine-id" 2>/dev/null)" != /etc/machine-id ]; then
        mkdir -p "$root/var/lib/dbus"
        ln -sfn /etc/machine-id "$root/var/lib/dbus/machine-id"
    fi
}

# ── Stage 1: check-deps ──────────────────────────────────────────────────────
run_stage 1 "check-deps" && {
    MISSING=()
    for cmd in dnf rpm rpm2cpio modinfo readelf akmodsbuild mksquashfs rsync cpio find xz gzip sha256sum; do
        command -v "$cmd" &>/dev/null || MISSING+=("$cmd")
    done
    if [ "${#MISSING[@]}" -gt 0 ]; then
        printf 'Missing build tools in the builder image: %s\n' "${MISSING[*]}" >&2
        echo "They come from the Dockerfile; ./docker-build.sh rebuilds the image." >&2
        exit 1
    fi
    builder_rel=$(. /etc/os-release && echo "$VERSION_ID")
    [ "$builder_rel" = "$FEDORA_RELEASE" ] \
        || die "The builder is Fedora $builder_rel but config/fedora-release says $FEDORA_RELEASE (Dockerfile FROM)"
    info "All dependencies found"
}

# ── Stage 2: bootstrap ───────────────────────────────────────────────────────
# The filesystem layout and the release identity. generic-release (not
# fedora-release): Fedora's trademark guidelines want derivatives unbranded.
# kernel-install's plugins are disabled before any kernel arrives: every larch
# initramfs is built by hand (no dracut), there is no GRUB/BLS entry to write
# (systemd-boot's entries are release files), and the kernel ships as the
# release's vmlinuz from /usr/lib/modules/<ver>/vmlinuz. 50-depmod stays.
run_stage 2 "bootstrap — Fedora $FEDORA_RELEASE filesystem into work/rootfs" && {
    if [ -d "$ROOTFS_DIR/usr" ]; then
        info "Base rootfs already exists, skipping the bootstrap. Use --clean to restart."
    else
        mkdir -p "$ROOTFS_DIR/etc/kernel/install.d"
        for p in 20-grub 50-dracut 51-dracut-rescue 60-kdump 90-loaderentry 90-uki-copy \
                 92-crashkernel 92-tuned 99-grub-mkconfig; do
            ln -sf /dev/null "$ROOTFS_DIR/etc/kernel/install.d/$p.install"
        done
        mount_chroot_pseudofs "$ROOTFS_DIR"
        dnf_root "$ROOTFS_DIR" install filesystem generic-release
        umount_chroot_pseudofs
    fi
}

# ── Stage 3: base-overlay ────────────────────────────────────────────────────
run_stage 3 "base-overlay — merge rootfs-overlay, install Sawmill and docker-compose" && {
    require_rootfs
    copy_overlay "$SYSTEM_DIR/rootfs-overlay" "$ROOTFS_DIR"
    install_sawmill "$ROOTFS_DIR"
    install_compose "$ROOTFS_DIR"
}

# ── Stage 4: base-configure ──────────────────────────────────────────────────
run_stage 4 "base-configure — install the base packages and configure" && {
    require_rootfs
    mount_chroot_pseudofs "$ROOTFS_DIR"
    copy_resolv "$ROOTFS_DIR"
    info "Installing config/packages.list"
    # shellcheck disable=SC2046
    dnf_root "$ROOTFS_DIR" install $(list_entries "$SYSTEM_DIR/config/packages.list")
    kver=$(rootfs_kver)
    [ -f "$ROOTFS_DIR/usr/lib/modules/$kver/vmlinuz" ] || die "No vmlinuz for kernel $kver in the rootfs"

    # The base's out-of-tree modules (config/akmods.list); the drivers'
    # are added to the image in stage 5.
    install_kmods "$ROOTFS_DIR" "$SYSTEM_DIR/config/akmods.list"

    chroot_run "$ROOTFS_DIR" "$SYSTEM_DIR/scripts/setup-chroot.sh"
    rm -f "$ROOTFS_DIR/setup-chroot.sh"
    umount_chroot_pseudofs
    # The packages may have replaced an overlay file (dnf has no conffile
    # prompts); put ours back.
    copy_overlay "$SYSTEM_DIR/rootfs-overlay" "$ROOTFS_DIR"
}

# ── Stage 5: image ───────────────────────────────────────────────────────────
run_stage 5 "image — the base, the drivers and the desktop in work/image, stripped" && {
    require_rootfs
    kver=$(rootfs_kver)
    root="$IMAGE_DIR"
    info "Copying the base → $root"
    mkdir -p "$root"
    # The pseudo-filesystems' mount points only; their contents (and any
    # left in the copy by an earlier run) never belong in an image.
    rsync -aHAX --numeric-ids --delete --delete-excluded \
        --exclude='/proc/*' --exclude='/sys/*' --exclude='/dev/*' --exclude='/run/*' \
        "$ROOTFS_DIR/" "$root/"
    mount_chroot_pseudofs "$root"
    copy_resolv "$root"
    # The kernel is the base's: every module is built for the one vmlinuz
    # the release ships.
    for d in $DRIVERS; do
        dir="$SYSTEM_DIR/drivers/$d"
        info "[$d] Installing the driver"
        if [ -f "$dir/akmods.list" ]; then install_kmods "$root" "$dir/akmods.list"; fi
        if [ -f "$dir/kmod-variants.list" ]; then install_kmod_variants "$root" "$dir/kmod-variants.list"; fi
        if [ -f "$dir/packages.list" ]; then
            # shellcheck disable=SC2046
            dnf_root "$root" install --exclude='kernel*' $(list_entries "$dir/packages.list")
        fi
        if [ -f "$dir/setup.sh" ]; then
            chroot_run "$root" "$dir/setup.sh"
            rm -f "$root/setup.sh"
        fi
    done
    info "[desktop] Installing the desktop's packages"
    # shellcheck disable=SC2046
    dnf_root "$root" install --exclude='kernel*' $(list_entries "$DESKTOP_DIR/packages.list")
    deps=()
    if [ -f "$DESKTOP_DIR/setup.sh" ]; then deps+=("$DESKTOP_DIR/setup.sh:desktop-setup.sh"); fi
    chroot_run "$root" "$SYSTEM_DIR/scripts/setup-desktop.sh" ${deps[@]+"${deps[@]}"}
    # After the packages, so the base's, the drivers' and the desktop's files win.
    copy_overlay "$SYSTEM_DIR/rootfs-overlay" "$root"
    for d in $DRIVERS; do
        if [ -d "$SYSTEM_DIR/drivers/$d/rootfs-overlay" ]; then
            copy_overlay "$SYSTEM_DIR/drivers/$d/rootfs-overlay" "$root"
        fi
    done
    if [ -d "$DESKTOP_DIR/rootfs-overlay" ]; then copy_overlay "$DESKTOP_DIR/rootfs-overlay" "$root"; fi
    strip_root "$root" system
    umount_chroot_pseudofs
    etc_links "$root"
    [ -d "$root/usr/lib/modules/$kver" ] || die "The image lost the modules of kernel $kver"
}

# ── Stage 6: make-squashfs ───────────────────────────────────────────────────
run_stage 6 "make-squashfs — $SYS_IMAGE" && {
    require_rootfs; require_image
    root="$IMAGE_DIR"
    # The release: shown by the updater, recorded on LARCHSYS at install.
    printf '%s\n' "$LARCH_VERSION" > "$root/usr/lib/larch/version"
    # os-release carries the release too (GNOME Settings → About shows
    # PRETTY_NAME): tag v0.7.2 → "Larch 0.7.2". The template is
    # rootfs-overlay/usr/lib/os-release; /etc/os-release is generic-release's
    # symlink to it.
    osrel="$root/usr/lib/os-release"
    ver=${LARCH_VERSION#v}
    sed -i -e "s/^VERSION=.*/VERSION=\"$ver\"/" \
           -e "s/^VERSION_ID=.*/VERSION_ID=$ver/" \
           -e "s/^PRETTY_NAME=.*/PRETTY_NAME=\"Larch $ver\"/" \
           -e '/^IMAGE_VERSION=/d' "$osrel"
    printf 'IMAGE_VERSION=%s\n' "$ver" >> "$osrel"
    ln -sfn ../usr/lib/os-release "$root/etc/os-release"
    # systemd-tmpfiles' root.conf (`z / 555`) would try to chmod the
    # read-only root at every boot; ship it with that mode already.
    chmod 555 "$root"
    out="$OUT_DIR/$SYS_IMAGE"
    rm -f "$out"
    info "mksquashfs (version $LARCH_VERSION)"
    # config/squashfs.exclude: build leftovers, /boot and the package
    # databases (see the file).
    mksquashfs "$root" "$out" \
        -comp zstd -Xcompression-level 19 -no-progress -noappend \
        -wildcards -ef "$SYSTEM_DIR/config/squashfs.exclude"
    info "$(basename "$out"): $(du -sh "$out" | cut -f1)"
}

# ── Stage 7: sys-initramfs ───────────────────────────────────────────────────
run_stage 7 "sys-initramfs — build sys.initramfs" && {
    require_rootfs
    build_dir="$WORK_DIR/sys-initramfs"
    init_initramfs_tree "$build_dir" "$SYSTEM_DIR/initramfs/sys/init"
    # The same disk drivers (and their firmware) as the installer and the
    # updater, filesystems and a keyboard (for the rescue shell). No network:
    # systemd's udev loads everything else from the image.
    bundle_modules "$build_dir" 1 "$MODS_BASE" "$MODS_DISK" "$MODS_INPUT"
    copy_bin_with_libs e2fsck "$build_dir"
    pack_initramfs "$build_dir" "$OUT_DIR/sys.initramfs"
}

# ── Stage 8: updater-initramfs ───────────────────────────────────────────────
run_stage 8 "updater-initramfs — build updater.initramfs" && {
    require_rootfs
    build_dir="$WORK_DIR/updater-initramfs"
    init_initramfs_tree "$build_dir" "$SYSTEM_DIR/initramfs/updater/init"
    # Exactly the installer's drivers: every disk and network driver of the
    # image's kernel, with their firmware.
    bundle_modules "$build_dir" 1 "$MODS_BASE" "$MODS_DISK" "$MODS_INPUT" "$MODS_NET"
    bundle_network "$build_dir"
    bundle_dialog "$build_dir" updater
    copy_bin_with_libs e2fsck "$build_dir"
    install -m 755 "$SYSTEM_DIR/updater/update.sh" "$build_dir/usr/sbin/larch-update"
    install -m 644 "$SYSTEM_DIR/updater/manage.sh" "$build_dir/usr/lib/larch/manage.sh"
    pack_initramfs "$build_dir" "$OUT_DIR/updater.initramfs"
}

# ── Stage 9: release-files ───────────────────────────────────────────────────
run_stage 9 "release-files — vmlinuz, bootloader, entries and SHA256SUMS" && {
    require_rootfs
    VMLINUZ="$(find_vmlinuz)"
    [ -f "$VMLINUZ" ] || die "Kernel vmlinuz not found in the rootfs (/usr/lib/modules/<ver>/vmlinuz)"
    kver=$(rootfs_kver)
    install -m 644 "$VMLINUZ" "$OUT_DIR/vmlinuz"
    # systemd-boot from the base (systemd-boot-unsigned; the image doesn't
    # carry it) and its config from bootloader/, as release files: the
    # installer and updater put them on LARCHEFI.
    efi="$ROOTFS_DIR/usr/lib/systemd/boot/efi/systemd-bootx64.efi"
    [ -f "$efi" ] || die "No systemd-bootx64.efi in the base rootfs (systemd-boot-unsigned in packages.list) — run stage 4"
    install -m 644 "$efi" "$OUT_DIR/BOOTX64.EFI"
    loader_dir="$WORK_DIR/loader"
    rm -rf "$loader_dir"
    install -D -m 644 "$SYSTEM_DIR/bootloader/loader.conf" "$loader_dir/loader/loader.conf"
    install -d "$loader_dir/loader/entries"
    install -m 644 "$SYSTEM_DIR/bootloader/entries/"*.conf "$loader_dir/loader/entries/"
    tar --format=ustar --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 \
        -cf "$OUT_DIR/loader.tar" -C "$loader_dir" loader
    files=(vmlinuz sys.initramfs updater.initramfs BOOTX64.EFI loader.tar "$SYS_IMAGE")
    for f in sys.initramfs updater.initramfs; do
        [ -f "$OUT_DIR/$f" ] || die "$OUT_DIR/$f is missing — run stages 7-8 first"
    done
    [ -f "$OUT_DIR/$SYS_IMAGE" ] || die "$OUT_DIR/$SYS_IMAGE is missing — run stages 5-6 first"
    [ -d "$IMAGE_DIR/usr/lib/modules/$kver" ] \
        || die "The image has no modules for the release's kernel $kver — rebuild it from stage 5"
    # Images of an older layout (base/driver/desktop layers, sys-<desktop>)
    # don't belong to this release.
    for f in "$OUT_DIR"/*.squashfs; do
        [ -e "$f" ] || continue
        [ "$(basename "$f")" = "$SYS_IMAGE" ] && continue
        info "Removing $(basename "$f") (not part of this build)"; rm -f "$f"
    done
    (cd "$OUT_DIR" && sha256sum "${files[@]}" > SHA256SUMS)
    info "Release files in $OUT_DIR (kernel $kver):"
    (cd "$OUT_DIR" && ls -lh "${files[@]}" SHA256SUMS)
}

log "System build: stages $START_STAGE-$END_STAGE complete"
