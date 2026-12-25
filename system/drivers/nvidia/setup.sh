#!/bin/bash
# system/drivers/nvidia/setup.sh — runs INSIDE the image's build root
# (system/build.sh stage 5), after its kmod and userspace packages are installed.
set -euo pipefail

# Save and restore video memory around suspend (modprobe.d/larch-nvidia.conf's
# NVreg_PreserveVideoMemoryAllocations); xorg-x11-drv-nvidia-580xx-power.
systemctl enable nvidia-suspend nvidia-resume nvidia-hibernate

# The closed kernel module (the open one refuses every GPU before Turing; see
# AKMODS_MACROS in system/build.sh): NVIDIA's closed nvidia.ko says "NVIDIA",
# the open one "Dual MIT/GPL".
kver=$(ls /usr/lib/modules)
license=$(modinfo -k "$kver" -F license nvidia)
[ "$license" = NVIDIA ] || { echo "nvidia.ko is the open kernel module (license: $license), not the closed one" >&2; exit 1; }
