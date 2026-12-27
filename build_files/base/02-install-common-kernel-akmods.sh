#!/usr/bin/bash

echo "::group:: ===$(basename "$0")==="

set -euo pipefail

#shellcheck source=build_files/shared/blossom-repo.sh
source /ctx/build_files/shared/blossom-repo.sh
#shellcheck source=build_files/shared/copr-helpers.sh
source /ctx/build_files/shared/copr-helpers.sh

# Which kernel this image ships (KERNEL_FLAVOR build-arg, see the Justfile):
#   ublue     - Universal Blue's build of Fedora's kernel from the akmods image
#               (mounted at /tmp/kernel-rpms), which anti-cheat in games like
#               Fortnite accepts. Every image but "custom" uses this one.
#   blossomos - our patched kernel from repo.blossomos.org (Apple T2 Touch Bar,
#               keyboard and WiFi patches), only in the "custom" image.
KERNEL_FLAVOR="${KERNEL_FLAVOR:-ublue}"

# BlossomOS kernel build
# Not derived from the KERNEL build-arg. KERNEL picks the closest matching
# ublue-os akmods image, whose ostree.linux label carries a fc45 dist tag,
# but repo.blossomos.org's kernel package NVR does not carry one. Bump this
# by hand whenever a new kernel build is published to repo.blossomos.org.
BLOSSOM_KERNEL_VERSION="7.3.11-300"

blossom_repo_setup

# Remove Existing Kernel
for pkg in kernel kernel{-core,-modules,-modules-core,-modules-extra,-tools-libs,-tools}; do
    rpm --erase "${pkg}" --nodeps || echo "Warning: Failed to remove $pkg"
done

# cleanup leftovers that are not covered by kernel-* packages for some reason
rm -rf /usr/lib/modules

case "${KERNEL_FLAVOR}" in
blossomos)
    # Install Kernel (pinned build from repo.blossomos.org, not Fedora's stock build)
    #
    # An ordinary `dnf5 install --enablerepo=...` can't be trusted to pick the
    # blossomos copy over a same or higher versioned one in the base Fedora
    # repos. Download the RPMs from the blossom repo explicitly and install the
    # local files, so there is no repo resolution to get wrong.
    KERNEL_PKGS=(
        "kernel-${BLOSSOM_KERNEL_VERSION}"
        "kernel-core-${BLOSSOM_KERNEL_VERSION}"
        "kernel-modules-${BLOSSOM_KERNEL_VERSION}"
        "kernel-modules-core-${BLOSSOM_KERNEL_VERSION}"
        "kernel-modules-extra-${BLOSSOM_KERNEL_VERSION}"
        "kernel-devel-${BLOSSOM_KERNEL_VERSION}"
        "kernel-devel-matched-${BLOSSOM_KERNEL_VERSION}"
    )

    mkdir -p /tmp/blossom-kernel
    dnf5 download --destdir=/tmp/blossom-kernel --disablerepo='*' --enablerepo="${BLOSSOM_REPO_ID}" "${KERNEL_PKGS[@]}"
    dnf5 install -y /tmp/blossom-kernel/*.rpm
    rm -rf /tmp/blossom-kernel

    # Files that only make sense with our kernel's patches, e.g. the T2
    # keyboard drivers for the initramfs, which the stock kernel lacks and
    # dracut would fail the build over.
    rsync -rvKl /ctx/system_files/custom/ /
    ;;
ublue)
    # kernel-devel(-matched) too, the akmods/dkms builds below need it
    dnf5 install -y \
        /tmp/kernel-rpms/kernel-[0-9]*.rpm \
        /tmp/kernel-rpms/kernel-core-*.rpm \
        /tmp/kernel-rpms/kernel-modules-*.rpm \
        /tmp/kernel-rpms/kernel-devel-*.rpm
    ;;
*)
    echo "ERROR: unknown KERNEL_FLAVOR '${KERNEL_FLAVOR}' (expected ublue or blossomos)" >&2
    exit 1
    ;;
esac

dnf5 versionlock add kernel kernel-devel kernel-devel-matched kernel-core kernel-modules kernel-modules-core kernel-modules-extra

# uname -r of whichever kernel was just installed
KREL="$(rpm -q kernel-core --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')"

# Secure boot signing, custom image only. kernel-blossomos' rpmbuild PE-signs
# vmlinuz itself, but (with no real signing HSM/token present) pesign
# silently falls back to Fedora's local self-test cert, which no one's shim
# trusts. Re-sign with BlossomOS' own key here so the result verifies against
# the MOK enrolled via /usr/share/blossomos/secureboot (see system_files) and
# iso's installer. Universal Blue's kernel stays signed with their key, which
# the installer enrolls too (and `adjust secureboot enroll-ublue` on systems
# installed before). Out-of-tree kmods are Universal Blue's, signed with their
# key, everywhere but the custom image and nvidia-legacy, where they're signed
# with BlossomOS' key (see build_files/shared/sign-kmods.sh).
mkdir -p /usr/share/blossomos/secureboot
cp /ctx/secureboot.der /usr/share/blossomos/secureboot/blossomos-secureboot.der
if [[ "${KERNEL_FLAVOR}" == "blossomos" ]]; then
    if [[ -f /run/secrets/SECUREBOOT_KEY ]]; then
        dnf5 -y install sbsigntools
        sbsign --key /run/secrets/SECUREBOOT_KEY --cert /ctx/secureboot.crt \
            --output "/usr/lib/modules/${KREL}/vmlinuz.signed" "/usr/lib/modules/${KREL}/vmlinuz"
        mv "/usr/lib/modules/${KREL}/vmlinuz.signed" "/usr/lib/modules/${KREL}/vmlinuz"
        dnf5 -y remove sbsigntools
    else
        echo "WARNING: no secure boot signing key (secureboot.key) - vmlinuz keeps rpmbuild's untrusted test signature, secure boot will fail"
    fi
fi

# Universal Blue's MOK, for `adjust secureboot enroll-ublue`. Kept in /usr,
# which every deployment gets as built: a new file in /etc can miss an
# installed system's /etc merge. /etc/pki/akmods/certs keeps a copy for akmods.
curl -f "https://github.com/ublue-os/akmods/raw/refs/heads/main/certs/public_key.der" --retry 3 -Lo /usr/share/blossomos/secureboot/akmods-ublue.der
openssl x509 -inform der -in /usr/share/blossomos/secureboot/akmods-ublue.der -noout
mkdir -p /etc/pki/akmods/certs
cp /usr/share/blossomos/secureboot/akmods-ublue.der /etc/pki/akmods/certs/akmods-ublue.der

# /var is a fresh, empty tmpfs for this RUN step (Containerfile.in mounts
# it that way), so /var/tmp doesn't have the usual world-writable sticky
# bit yet. akmods drops privileges to the akmods user via runuser to run
# rpmbuild, which needs to write there; without this every akmods build
# (here on the custom image, and nvidia-legacy's in 04-nvidia-legacy.sh)
# fails with "Permission denied" writing to /var/tmp.
mkdir -p /var/tmp
chmod 1777 /var/tmp

# Out-of-tree kernel modules.
#
# ublue: Universal Blue's precompiled kmods from the akmods image, the way
# Bazzite gets them. They are built for exactly this kernel and already signed
# with Universal Blue's key, so every module this image loads is signed by the
# same MOK as the kernel, nothing by a key of our own. Easy Anti-Cheat v2
# (Fortnite) wants distribution-signed modules only; sign-kmods.sh checks it.
# OpenRazer only comes along when Universal Blue builds it for this kernel
# flavor.
#
# blossomos: our patched kernel has no precompiled kmods, so build them here
# and let sign-kmods.sh sign them with BlossomOS' key.
if [[ "${KERNEL_FLAVOR}" == "ublue" ]]; then
    shopt -s nullglob
    KMOD_RPMS=(
        /tmp/rpms/common/xone-kmod-common-*.rpm
        /tmp/rpms/kmods/kmod-xone-*.rpm
        /tmp/rpms/common/v4l2loopback-*.rpm
        /tmp/rpms/kmods/kmod-v4l2loopback-*.rpm
        # openrazer-kmod-common, shipped as "openrazer" (udev rules, plugdev
        # group) since Fedora 45
        /tmp/rpms/common/openrazer-*.rpm
        /tmp/rpms/kmods/kmod-openrazer-*.rpm
    )
    shopt -u nullglob
    for kmod in xone v4l2loopback; do
        printf '%s\n' "${KMOD_RPMS[@]}" | grep -q "/kmod-${kmod}-${KREL}-" ||
            { echo "ERROR: Universal Blue's akmods image has no kmod-${kmod} for ${KREL}" >&2; exit 1; }
    done
    dnf5 -y install "${KMOD_RPMS[@]}"
    if printf '%s\n' "${KMOD_RPMS[@]}" | grep -q "/kmod-openrazer-"; then
        # hardware:razer's openrazer-daemon hard-requires
        # openrazer-kernel-modules-dkms, which kmod-openrazer makes redundant
        # (and which would build modules signed by nobody's key). Install the
        # daemon's other dependencies through dnf and the daemon itself
        # without that one.
        dnf -y config-manager addrepo --overwrite --from-repofile=https://openrazer.github.io/hardware:razer.repo
        mkdir -p /tmp/openrazer
        dnf5 -y download --destdir=/tmp/openrazer openrazer-daemon
        mapfile -t OPENRAZER_DEPS < <(rpm -qp --requires /tmp/openrazer/openrazer-daemon-*.rpm |
            grep -v -e '^rpmlib(' -e '^openrazer-kernel-modules-dkms')
        dnf5 -y install "${OPENRAZER_DEPS[@]}"
        # dnf only imports a repo's key when it installs from that repo, and
        # plain rpm refuses the daemon without it (NOKEY)
        while read -r key; do
            rpm --import "${key//\$releasever/$(rpm -E %fedora)}"
        done < <(sed -n 's/^gpgkey=//p' /etc/yum.repos.d/hardware:razer.repo)
        rpm -i --nodeps /tmp/openrazer/openrazer-daemon-*.rpm
        rm -rf /tmp/openrazer
        sed -i 's@enabled=1@enabled=0@g' /etc/yum.repos.d/hardware:razer.repo
    fi
else
    # xone (Xbox controller/wireless adapter) from ublue-os' own akmods COPR,
    # as an akmod (dkms-buildable source) instead of the precompiled kmod-xone
    # mounted from the akmods image, which is built against Fedora's stock
    # fc45-tagged kernel and can never match the custom image's kernel-uname-r.
    #
    # akmod-* packages' own %post/%posttrans hooks always try (and, as root
    # inside a container build, always fail non-critically) to auto-build
    # immediately on install; dnf5 reports that as a failed transaction even
    # though the package's files land fine, so this is always wrapped in
    # `|| true` and followed by an explicit akmods build below.
    copr_install_isolated "ublue-os/akmods" akmod-xone xone-kmod-common || true
    akmods --force --kernels "${KREL}" --kmod xone || true

    # v4l2loopback from RPM Fusion, same reasoning as xone above
    #
    # Fetched with curl (not `dnf install <url>`) so a corrupted/truncated
    # transfer is retried instead of landing straight in the persistent
    # /var/cache/libdnf5 cache mount, where a bad file would keep failing
    # every subsequent build until manually evicted.
    curl "https://download1.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm -E %fedora).noarch.rpm" \
        --retry 3 -Lo /tmp/rpmfusion-free-release.rpm
    dnf5 install -y /tmp/rpmfusion-free-release.rpm
    rm -f /tmp/rpmfusion-free-release.rpm
    dnf -y install akmod-v4l2loopback || true
    for repo in /etc/yum.repos.d/rpmfusion-free*.repo /usr/share/dnf5/repos.d/rpmfusion-free*.repo; do
        if [[ -f "$repo" ]]; then
            sed -i 's@enabled=1@enabled=0@g' "$repo"
        fi
    done
    akmods --force --kernels "${KREL}" --kmod v4l2loopback || true

    # OpenRazer from hardware:razer repo (not a COPR)
    dnf -y config-manager addrepo --overwrite --from-repofile=https://openrazer.github.io/hardware:razer.repo
    dnf -y install openrazer-daemon || true
    sed -i 's@enabled=1@enabled=0@g' /etc/yum.repos.d/hardware:razer.repo

    # openrazer-kernel-modules-dkms' %posttrans hook builds against the running
    # container's kernel (the build host's, not ours) and fails. Files are
    # already on disk by then, so retarget the dkms build at the image's kernel.
    dkms autoinstall -k "${KREL}" || true
fi

echo "::endgroup::"
