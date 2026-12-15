# shared/lib/sys.sh — LARCHSYS's system image and the root it forms
# Sourced by sys.initramfs, the installer and the updater; not executable on
# its own. Defines nothing but variables and functions.
#
# A release's OS root is one squashfs image, system.squashfs (system/build.sh:
# the base, every driver — NVIDIA's included — and the desktop), loop-mounted
# read-only as /.
#
# On LARCHSYS (SYS_DIR):
#   sys/system.squashfs      the image
#   sys/version              the release tag
# An update builds sys.new/ beside it and swaps the directories
# (install_system); sys/init falls back to sys.old/ if a swap was cut off
# between its two renames.

SYS_DIR=sys
SYS_IMAGE=system.squashfs

# sys_dir <larchsys-mount>: the installed system's directory (sys/, or
# sys.old/ after a cut-off swap). Returns 1 if there is none.
sys_dir() {
    for _s in "$1/$SYS_DIR" "$1/$SYS_DIR.old"; do
        [ -s "$_s/$SYS_IMAGE" ] && { echo "$_s"; return 0; }
    done
    return 1
}

# mount_system <dir> <root>: <dir>/system.squashfs loop-mounted read-only at
# <root>.
mount_system() {
    mkdir -p "$2" || return 1
    mount -t squashfs -o ro,loop "$1/$SYS_IMAGE" "$2"
}

# umount_system <root>: undo mount_system.
umount_system() {
    umount "$1" 2>/dev/null || umount -l "$1" 2>/dev/null || true
}

# install_system <stage> <larchsys-mount> <version>: the downloaded image
# (<stage>/system.squashfs) as the installed system. It is moved into
# <larchsys-mount>/sys.new/ with the version file, then the directories are
# swapped: sys → sys.old, sys.new → sys (ext4 renames), and sys.old is deleted.
install_system() {
    _new="$2/$SYS_DIR.new"
    # A swap cut off between its renames left only sys.old: that's the
    # installed system until this one is in place.
    if [ ! -d "$2/$SYS_DIR" ] && [ -d "$2/$SYS_DIR.old" ]; then
        mv "$2/$SYS_DIR.old" "$2/$SYS_DIR" || return 1
    fi
    rm -rf "$_new" "$2/$SYS_DIR.old"
    mkdir -p "$_new" || return 1
    mv -f "$1/$SYS_IMAGE" "$_new/$SYS_IMAGE" || return 1
    printf '%s\n' "$3" > "$_new/version" || return 1
    sync
    if [ -d "$2/$SYS_DIR" ]; then mv "$2/$SYS_DIR" "$2/$SYS_DIR.old" || return 1; fi
    mv "$_new" "$2/$SYS_DIR" || return 1
    sync
    rm -rf "$2/$SYS_DIR.old"
    unset _new
}
