#!/usr/bin/bash

echo "::group:: ===$(basename "$0")==="

set -eoux pipefail

# Make every out-of-tree kernel module verify under secure boot lockdown.
#
# On the ublue kernel (every image but custom) the kmods are Universal Blue's
# precompiled ones, already signed with their key, the MOK their kernel is
# signed with too. They keep that signature: Easy Anti-Cheat v2 (Fortnite)
# accepts distribution-signed modules only, like on Bazzite, so a module
# signed by a key of ours could get the machine refused. Anything else there
# fails the build, unless ALLOW_BLOSSOMOS_SIGNED_KMODS=1 (nvidia-legacy:
# Universal Blue has no precompiled 580 kmod), which signs it with
# BlossomOS' key.
#
# On the custom image's kernel the kmods are built here (akmods leaves them
# unsigned, dkms signs with a throwaway key), so all of them are signed with
# the key whose cert is enrolled as a MOK via /usr/share/blossomos/secureboot.
#
# Must run in the same RUN step as, and after, whatever built the modules,
# with the SECUREBOOT_KEY secret mounted when something needs our signature.

KREL="$(rpm -q kernel-core --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}')"
SIGN_FILE="/usr/src/kernels/${KREL}/scripts/sign-file"
SIGN_HASH="$(sed -n 's/^CONFIG_MODULE_SIG_HASH="\(.*\)"$/\1/p' "/usr/lib/modules/${KREL}/config")"
SIG_MAGIC=$'~Module signature appended~\n'
KERNEL_FLAVOR="${KERNEL_FLAVOR:-ublue}"
# Serial of Universal Blue's kmod signing cert, as modinfo prints sig_key
UBLUE_SERIAL="$(openssl x509 -inform der -in /usr/share/blossomos/secureboot/akmods-ublue.der -noout -serial | cut -d= -f2)"

# Drop an existing appended signature, so the module ends up with exactly
# one: ours. Trailer layout is <sig><struct module_signature (12 bytes, sig
# length as a big-endian u32 in the last 4)><magic (28 bytes)>.
strip_module_sig() {
    local ko="$1" size siglen
    [[ "$(tail -c 28 "${ko}")" == "${SIG_MAGIC%$'\n'}" ]] || return 0
    size="$(stat -c %s "${ko}")"
    siglen="$(tail -c 32 "${ko}" | head -c 4 | od -An -tu4 --endian=big | tr -d ' ')"
    truncate -s "$((size - siglen - 12 - 28))" "${ko}"
}

sign_failed=0
while IFS= read -r -d '' mod; do
    case "${mod}" in
    *.ko.xz) ko="${mod%.xz}" ;;
    *.ko) ko="${mod}" ;;
    *) continue ;;
    esac

    if [[ "${KERNEL_FLAVOR}" == "ublue" ]]; then
        if [[ "$(modinfo -F sig_key "${mod}" | tr -d ':')" == "${UBLUE_SERIAL}" ]]; then
            echo "Keeping Universal Blue's signature: ${mod}"
            continue
        fi
        if [[ "${ALLOW_BLOSSOMOS_SIGNED_KMODS:-0}" != "1" ]]; then
            echo "Error: ${mod} is not signed by Universal Blue; Easy Anti-Cheat v2 could refuse this image"
            sign_failed=1
            continue
        fi
    fi

    if [[ ! -f /run/secrets/SECUREBOOT_KEY ]]; then
        echo "WARNING: no secure boot signing key (secureboot.key) - ${mod} stays unsigned, secure boot will reject it"
        continue
    fi

    [[ "${mod}" == *.ko.xz ]] && xz -d "${mod}"
    strip_module_sig "${ko}"
    "${SIGN_FILE}" "${SIGN_HASH}" /run/secrets/SECUREBOOT_KEY /ctx/secureboot.der "${ko}"

    if [[ "${mod}" == *.ko.xz ]]; then
        # Same xz parameters as the kernel's own modules, the in-kernel
        # decompressor only handles crc32 checks
        xz -f --check=crc32 --lzma2=dict=1MiB "${ko}"
    fi

    [[ "$(modinfo -F signer "${mod}")" == "BlossomOS Secure Boot" ]] ||
        { echo "Error: ${mod} did not end up signed by BlossomOS Secure Boot"; exit 1; }
done < <(find "/usr/lib/modules/${KREL}/extra" "/usr/lib/modules/${KREL}/updates" \
    -name '*.ko*' -print0 2>/dev/null)

[[ "${sign_failed}" == "0" ]] || exit 1

depmod -a "${KREL}"

echo "::endgroup::"
