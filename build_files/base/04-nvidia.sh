#!/usr/bin/bash

echo "::group:: ===$(basename "$0")==="

set -eoux pipefail

#shellcheck source=build_files/shared/copr-helpers.sh
source /ctx/build_files/shared/copr-helpers.sh

# Not available for Fedora 45 yet
dnf config-manager setopt excludepkgs=golang-github-nvidia-container-toolkit

# ublue-os-nvidia-addons (repo files, nvidia CDI service, SELinux policy)
# from Universal Blue's akmods-nvidia-open image, none of it is
# kernel-version sensitive.
dnf5 -y install /tmp/rpms/nvidia/ublue-os/ublue-os-nvidia-addons-*.rpm

dnf5 config-manager setopt fedora-nvidia*.enabled=1 nvidia-container-toolkit.enabled=1

KERNEL_UNAME_R="$(rpm -q kernel-core --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')"

if [[ "${KERNEL_FLAVOR:-ublue}" == "ublue" ]]; then
    # Universal Blue's precompiled kmod-nvidia (open modules) and the
    # matching userspace driver from the same image, as Bazzite does. Built
    # for exactly this kernel and signed with Universal Blue's key, so
    # nothing here needs a signature of ours (see sign-kmods.sh).
    dnf5 -y install \
        /tmp/rpms/nvidia/kmods/kmod-nvidia-"${KERNEL_UNAME_R}"-*.rpm \
        /tmp/rpms/nvidia/nvidia/*.rpm
else
    # The custom image's kernel has no precompiled kmod-nvidia: it
    # hard-requires the stock kernel's kernel-uname-r. Build the open kmod
    # here instead.
    #
    # Pin an exact NVR so the akmod and the userspace driver below resolve to
    # the same release even if negativo17 publishes a new build mid-transaction.
    DRIVER_VERSION="$(dnf5 info akmod-nvidia | grep -E '^Version|^Release' | awk '{print $3}' | xargs | sed 's/ /-/')"
    # akmod-nvidia's own %post always tries (and, as root inside a container
    # build, always fails non-critically) to auto-build immediately on
    # install; dnf5 reports that as a failed transaction even though the
    # package's files land fine, so this is wrapped and followed by an
    # explicit akmods build below.
    dnf5 -y install "akmod-nvidia-${DRIVER_VERSION}" || true

    # Our own kernel, not the running container host's. akmod-nvidia builds the
    # open kernel modules (vs. proprietary) when KERNEL_MODULE_TYPE=open, same
    # as ublue-os/akmods' own build script for this exact package.
    export KERNEL_MODULE_TYPE=open
    akmods --force --kernels "${KERNEL_UNAME_R}" --kmod nvidia
fi
modinfo /usr/lib/modules/"${KERNEL_UNAME_R}"/extra/nvidia/nvidia{,-drm,-modeset,-peermem,-uvm}.ko.xz >/dev/null ||
    (find /var/cache/akmods/nvidia/ -name '*.failed.log' -print -exec cat {} \; && exit 1)

dnf5 -y install \
    nvidia-driver \
    nvidia-driver-cuda \
    nvidia-modprobe \
    nvidia-persistenced \
    nvidia-settings \
    nvidia-xconfig \
    nvidia-container-toolkit \
    egl-wayland \
    libva-nvidia-driver

# Read straight from the built module rather than `rpm -q kmod-nvidia`:
# akmods registers it under a kernel-embedded name like
# kmod-nvidia-${KERNEL_UNAME_R}, not the bare name.
KMOD_VERSION="$(modinfo -F version /usr/lib/modules/"${KERNEL_UNAME_R}"/extra/nvidia/nvidia.ko.xz)"
KMOD_LICENSE="$(modinfo -F license /usr/lib/modules/"${KERNEL_UNAME_R}"/extra/nvidia/nvidia.ko.xz)"
NVIDIA_DRIVER_VERSION="$(rpm -q --queryformat '%{VERSION}' nvidia-driver)"
if [[ "${KMOD_LICENSE}" != "Dual MIT/GPL" ]]; then
    echo "Error: expected the open NVIDIA kmod, got license ${KMOD_LICENSE}"
    exit 1
fi
if [[ "${KMOD_VERSION}" != "${NVIDIA_DRIVER_VERSION}" ]]; then
    echo "Error: kmod-nvidia version (${KMOD_VERSION}) does not match nvidia-driver version (${NVIDIA_DRIVER_VERSION})"
    exit 1
fi

dnf5 config-manager setopt fedora-nvidia*.enabled=0 nvidia-container-toolkit.enabled=0

semodule --verbose --install /usr/share/selinux/packages/nvidia-container.pp

# Put the KMS option where dracut reads it when composing the initramfs.
# negativo17 dropped this file from the 615+ branches (modeset defaults to
# on there, and nvidia-drm.modeset=1 is set via kargs below anyway).
if [[ -f /etc/modprobe.d/nvidia-modeset.conf ]]; then
    install -Dm0644 /etc/modprobe.d/nvidia-modeset.conf /usr/lib/modprobe.d/nvidia-modeset.conf
fi

# force driver load to fix black screen on boot for nvidia desktops, and
# pre-load intel/amd iGPU else chromium web browsers fail to use hardware
# acceleration
sed -i 's@omit_drivers@force_drivers@g' /usr/lib/dracut/dracut.conf.d/99-nvidia.conf
sed -i 's@ nvidia @ i915 amdgpu nvidia @g' /usr/lib/dracut/dracut.conf.d/99-nvidia.conf

rm -f /usr/share/vulkan/icd.d/nouveau_icd.*.json
ln -sf libnvidia-ml.so.1 /usr/lib64/libnvidia-ml.so
tee /usr/lib/bootc/kargs.d/00-nvidia.toml <<EOF
kargs = ["rd.driver.blacklist=nouveau", "modprobe.blacklist=nouveau", "nvidia-drm.modeset=1", "initcall_blacklist=simpledrm_platform_driver_init"]
EOF

[ -d /ctx/system_files/nvidia ] && rsync -rvKl /ctx/system_files/nvidia/ /

echo "::endgroup::"
