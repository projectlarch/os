# tools/qemu-lib.sh — sourced by test-qemu.sh and test-auto.sh: QEMU from the
# host's packages or, where there is no package manager (larch-os itself), from
# a QEMU AppImage, and the AppImage's UEFI firmware.

# AppImages with a self-updater (pkgforge-dev's, e.g. QEMU installed by
# Sawmill) otherwise open an "Allow … to check for updates?" dialog at every
# run and wait for it.
export DISABLE_AUTO_UPDATES=1

# qemu_detect: QEMU_APPIMAGE, unless already set, when there is no
# qemu-system-x86_64 from the host's packages: a qemu-system-x86_64 on PATH
# that links to an AppImage (it brings no qemu-img or OVMF.fd with it),
# ~/Applications/*QEMU*.AppImage, or QEMU installed by Sawmill.
qemu_detect() {
    local p g
    [[ -z "${QEMU_APPIMAGE:-}" ]] || return 0
    p=$(command -v qemu-system-x86_64 || true)
    if [[ -n "$p" ]]; then
        p=$(readlink -f "$p")
        [[ "$p" != *.AppImage ]] || QEMU_APPIMAGE=$p
        return 0
    fi
    for g in "$HOME/Applications/*QEMU*.AppImage" \
             "$HOME/.local/share/sawmill/github.com/*/*QEMU*/app.AppImage"; do
        QEMU_APPIMAGE=$(compgen -G "$g" | head -n1 || true)
        [[ -z "$QEMU_APPIMAGE" ]] || return 0
    done
    echo "No qemu-system-x86_64 on PATH, no ~/Applications/*QEMU*.AppImage and no QEMU from Sawmill" >&2
    exit 1
}

# qemu_appimage_uefi <dest>: edk2's x86_64 UEFI code image out of
# $QEMU_APPIMAGE (the split image: 0x37C000 bytes of code, mapped as pflash with
# a 0x84000-byte vars image). AppImages keep it under different names
# (share/qemu/edk2-x86_64-code.fd; pkgforge-dev's share/edk2/x64/OVMF_CODE.4m.fd);
# taken with the runtime's own --appimage-extract, since the AppImages don't all
# run a shell when asked.
qemu_appimage_uefi() {
    local dest=$1 tmp f
    tmp=$(mktemp -d "$dest.XXXXXX")
    (
        cd "$tmp"
        "$QEMU_APPIMAGE" --appimage-extract 'share/qemu/edk2-x86_64-code.fd' >/dev/null 2>&1 || true
        "$QEMU_APPIMAGE" --appimage-extract 'share/edk2/x64/OVMF_CODE.4m.fd' >/dev/null 2>&1 || true
    )
    f=$(find "$tmp" -type f \( -name edk2-x86_64-code.fd -o -name OVMF_CODE.4m.fd \) | head -n1)
    if [[ -z "$f" || $(stat -c %s "$f") -ne 3653632 ]]; then
        rm -rf "${tmp:?}"
        echo "No x86_64 UEFI code image (edk2-x86_64-code.fd / OVMF_CODE.4m.fd, 0x37C000 bytes) in $QEMU_APPIMAGE" >&2
        exit 1
    fi
    mv "$f" "$dest"
    rm -rf "${tmp:?}"
}
