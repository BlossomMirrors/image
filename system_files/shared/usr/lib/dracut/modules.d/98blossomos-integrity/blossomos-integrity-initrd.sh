#!/usr/bin/bash
# BlossomOS integrity, initramfs side.
#
# This runs from the initramfs, which ships inside the signed image and which
# GRUB measures into PCR 9, so a verifier that trusts PCR 9 can trust what this
# script records. see docs/INTEGRITY.md in the image repository.
#
#   measure     record the deployment about to boot into PCR 15 and, in
#               integrity mode, refuse to boot anything that isn't an
#               unmodified, signature-verified BlossomOS image
#
# Outside integrity mode this must never fail: the measure unit powers the
# machine off on failure.

set -uo pipefail

CONF_DIR=/usr/lib/blossomos/integrity
STATE_DIR=/run/blossomos-integrity
PCR=15
# Written by `blossomos-integrity enable-verity` once every object of the
# repository and every composefs image carries fs-verity.
REPO=/sysroot/ostree/repo
OBJECTS="${REPO}/objects"
VERITY_STAMP="${REPO}/blossomos-verity"
# Written right before a boot that enforces fs-verity, removed by
# blossomos-verity-confirm.service once that boot came up.
VERITY_PENDING="${REPO}/blossomos-verity-pending"
# Why fs-verity was turned off again after a failed boot.
VERITY_FAILED="${REPO}/blossomos-verity-failed"
# Deployments whose every object was found with fs-verity. fs-verity can't be
# turned off again and a deployment's objects never change, so these skip the
# full check (several seconds for a desktop image) on later boots.
VERITY_CHECKED="${REPO}/blossomos-verity-checked"

log() {
    echo "blossomos-integrity: $*" >&2
}

integrity_mode() {
    grep -qw 'blossomos.integrity=1' /proc/cmdline
}

# systemd only measures on systems booted through systemd-stub (a UKI) and
# silently does nothing under shim + GRUB, leaving PCR 15 empty.
# SYSTEMD_FORCE_MEASURE makes it measure anyway; it also writes the event to
# /run/log/systemd/tpm2-measure.log, which a remote verifier replays.
extend() {
    [[ -x /usr/lib/systemd/systemd-pcrextend ]] || return 1
    SYSTEMD_FORCE_MEASURE=1 /usr/lib/systemd/systemd-pcrextend --graceful --pcr="${PCR}" "$1"
}

# Everything that makes a deployment differ from the image it was pulled
# from: client-side layering, overrides, a locally regenerated initramfs.
local_modifications() {
    awk -F= '
        /^\[/ { section = $0; next }
        section == "[packages]" && $2 != "" { print "packages" }
        section == "[overrides]" && $2 != "" { print "overrides" }
        section == "[modules]" && $2 != "" { print "modules" }
        section == "[rpmostree]" && $1 == "regenerate-initramfs" && $2 == "true" { print "initramfs" }
        section == "[rpmostree]" && $1 == "initramfs-etc" && $2 != "" { print "initramfs-etc" }
    ' "$1" | sort -u | tr '\n' ',' | sed 's/,$//'
}

signed_blossomos_origin() {
    local ref="$1" repo
    [[ "${ref}" =~ ^ostree-image-signed:(docker://|registry:)(.+)$ ]] || return 1
    repo="${BASH_REMATCH[2]}"
    repo="${repo%@*}"
    [[ "${repo##*/}" == *:* ]] && repo="${repo%:*}"
    local line
    while read -r line; do
        [[ "${line}" == "${repo}" ]] && return 0
    done <"${CONF_DIR}/signed-repos"
    return 1
}

# The fs-verity digest of the composefs image ostree-prepare-root is about to
# mount as /usr, or "none". The image's signed reference values name the
# digest each image must produce.
composefs_digest() {
    local image="$1/.ostree.cfs"
    [[ -f "${image}" ]] && command -v composefs-info >/dev/null || { echo none; return; }
    composefs-info measure-file "${image}" 2>/dev/null || echo none
}

SYSROOT_WAS_RO=
sysroot_rw() {
    [[ -n "${SYSROOT_WAS_RO}" ]] && return 0
    if awk '$2 == "/sysroot" { n = split($4, o, ","); for (i = 1; i <= n; i++) if (o[i] == "ro") f = 1 } END { exit !f }' /proc/mounts; then
        mount -o remount,rw /sysroot || return 1
        SYSROOT_WAS_RO=yes
    else
        SYSROOT_WAS_RO=no
    fi
}

sysroot_restore() {
    [[ -n "${SYSROOT_WAS_RO}" ]] || return 0
    sync
    [[ "${SYSROOT_WAS_RO}" == yes ]] && mount -o remount,ro /sysroot
    SYSROOT_WAS_RO=
}

# The composefs mode prepare-root would use without us: the kernel argument
# wins, then the first prepare-root.conf of the initramfs.
requested_composefs_mode() {
    local karg conf
    karg="$(tr ' ' '\n' </proc/cmdline | sed -n 's/^ostree\.prepare-root\.composefs=//p' | tail -n1)"
    if [[ -n "${karg}" ]]; then
        echo "${karg}"
        return
    fi
    for conf in /etc/ostree/prepare-root.conf /run/ostree/prepare-root.conf /usr/lib/ostree/prepare-root.conf; do
        [[ -f "${conf}" ]] || continue
        awk -F= '
            /^\[/ { section = $0; next }
            section == "[composefs]" {
                key = $1; val = $2
                gsub(/[ \t]/, "", key); gsub(/[ \t]/, "", val)
                if (key == "enabled") enabled = val
                if (key == "keypath" && val != "") signed = 1
            }
            END {
                if (enabled == "") enabled = "maybe"
                if (signed && enabled != "no" && enabled != "0" && enabled != "false") enabled = "signed"
                print enabled
            }
        ' "${conf}"
        return
    done
    echo maybe
}

# Every file /usr of the deployment reads through composefs: its composefs
# image and each object the image references, one absolute path per line.
verity_files() {
    local deploy="$1" out="$2"
    echo "${deploy}/.ostree.cfs" >"${out}"
    if command -v composefs-info >/dev/null; then
        composefs-info objects "${deploy}/.ostree.cfs" 2>/dev/null | sed "s|^|${OBJECTS}/|" >>"${out}" && return 0
    fi
    find "${OBJECTS}" -type f -name '*.file' >>"${out}"
}

# Paths of the list (file $1) whose fs-verity flag lsattr doesn't show. A path
# lsattr can't read at all counts as unsealed too.
unsealed() {
    xargs -d '\n' -r lsattr -d -- <"$1" 2>/dev/null | awk '$1 ~ /V/ { print $2 }' >"$1.sealed"
    awk 'NR == FNR { ok[$0] = 1; next } !($0 in ok)' "$1.sealed" "$1"
}

# Enable fs-verity on everything of the deployment that lacks it. Succeeds
# only when, afterwards, every object exists and carries fs-verity.
repair_verity() {
    local deploy="$1" list="${STATE_DIR}/verity-files" todo="${STATE_DIR}/verity-todo" missing f n
    command -v lsattr >/dev/null || { log "lsattr is missing from the initramfs"; return 1; }
    [[ -f "${deploy}/.ostree.cfs" ]] || { log "${deploy} has no composefs image"; return 1; }
    if command -v composefs-info >/dev/null; then
        missing="$(composefs-info --basedir="${OBJECTS}" missing-objects "${deploy}/.ostree.cfs" 2>/dev/null | head -n1)"
        [[ -z "${missing}" ]] || { log "object ${missing} of ${deploy##*/} is missing from the repository"; return 1; }
    fi
    verity_files "${deploy}" "${list}"
    unsealed "${list}" >"${todo}"
    n="$(wc -l <"${todo}")"
    [[ "${n}" -eq 0 ]] && return 0

    command -v fsverity >/dev/null || { log "${n} files lack fs-verity and fsverity is missing from the initramfs"; return 1; }
    sysroot_rw || { log "can't remount /sysroot read-write to enable fs-verity"; return 1; }
    log "enabling fs-verity on ${n} files, this can take a few minutes"
    plymouth display-message --text="Preparing verified system files, this can take a few minutes" 2>/dev/null || true
    while IFS= read -r f; do
        fsverity enable "${f}" >/dev/null 2>&1
    done <"${todo}"
    plymouth display-message --text="" 2>/dev/null || true

    # Have ostree seal the objects it writes from now on
    case "$(ostree --repo="${REPO}" config get ex-integrity.fsverity 2>/dev/null)" in
        yes|true|1) ;;
        *) ostree --repo="${REPO}" config set ex-integrity.fsverity yes 2>/dev/null ;;
    esac

    unsealed "${list}" >"${todo}"
    n="$(wc -l <"${todo}")"
    [[ "${n}" -eq 0 ]] || { log "${n} files still lack fs-verity, e.g. $(head -n1 "${todo}")"; return 1; }
    return 0
}

# Mount the composefs image the way prepare-root will, with fs-verity
# required, and read what the boot needs first. Catches what the flags alone
# can't: a kernel without overlayfs verity support, or digests that don't
# match the image.
verity_mount_test() {
    local deploy="$1" mnt="${STATE_DIR}/verity-test" f rc=0 read=0
    command -v mount.composefs >/dev/null || { log "mount.composefs is missing from the initramfs"; return 1; }
    mkdir -p "${mnt}"
    if ! mount.composefs -o ro,verity,basedir="${OBJECTS}" "${deploy}/.ostree.cfs" "${mnt}" 2>/dev/null; then
        log "can't mount ${deploy##*/} with fs-verity required"
        return 1
    fi
    for f in usr/lib/systemd/systemd usr/lib64/ld-linux-x86-64.so.2 usr/lib64/libc.so.6 usr/bin/bash; do
        [[ -e "${mnt}/${f}" ]] || continue
        if head -c 4096 "${mnt}/${f}" >/dev/null 2>&1; then
            read=$((read + 1))
        else
            log "/${f} is unreadable with fs-verity required"
            rc=1
        fi
    done
    umount "${mnt}" 2>/dev/null
    [[ "${read}" -gt 0 ]] || { log "found nothing to read in ${deploy##*/}"; rc=1; }
    return "${rc}"
}

# Make ostree-prepare-root require fs-verity for this boot, for the composefs
# image and every object it references, so no file under /usr can be swapped
# or modified. This must never stop a machine from booting:
#  - only on devices that ran `blossomos-integrity enable-verity` (the stamp);
#  - only when every object exists and carries fs-verity (missing flags are
#    repaired first) and a test mount with verity required reads fine;
#  - each enforcing boot leaves VERITY_PENDING behind, which
#    blossomos-verity-confirm.service removes once the boot came up. Still
#    finding it means the previous enforcing boot failed, and verity is
#    turned off until enable-verity is run again.
# prepare-root reads /etc/ostree/prepare-root.conf of the initramfs instead of
# /usr/lib's when it exists, so copy it whole.
enforce_verity() {
    local deploy="$1"
    [[ -s "${VERITY_STAMP}" ]] || return 1

    if [[ -e "${VERITY_PENDING}" ]]; then
        sysroot_rw || { log "can't remount /sysroot read-write"; return 1; }
        log "the last boot with fs-verity enforced didn't come up; turning fs-verity off, run 'blossomos-integrity enable-verity' to try again"
        echo "boot of $(cat "${VERITY_PENDING}" 2>/dev/null) with fs-verity enforced did not come up" >"${VERITY_FAILED}"
        rm -f "${VERITY_STAMP}" "${VERITY_PENDING}"
        return 1
    fi

    local checked=no d
    grep -qxF "${deploy##*/}" "${VERITY_CHECKED}" 2>/dev/null && checked=yes
    if [[ "${checked}" == no ]]; then
        repair_verity "${deploy}" || { log "booting without fs-verity enforced"; return 1; }
    fi
    verity_mount_test "${deploy}" || { log "booting without fs-verity enforced"; return 1; }

    sysroot_rw || { log "can't remount /sysroot read-write, booting without fs-verity enforced"; return 1; }
    if [[ "${checked}" == no ]]; then
        # Remember this one, forget deployments that are gone
        {
            for d in /sysroot/ostree/deploy/*/deploy/*.*; do
                [[ -d "${d}" ]] || continue
                d="${d##*/}"
                [[ "${d}" == "${deploy##*/}" ]] || ! grep -qxF "${d}" "${VERITY_CHECKED}" 2>/dev/null || echo "${d}"
            done
            echo "${deploy##*/}"
        } >"${VERITY_CHECKED}.tmp" && mv -f "${VERITY_CHECKED}.tmp" "${VERITY_CHECKED}"
    fi
    echo "${deploy##*/}" >"${VERITY_PENDING}" && sync || return 1
    mkdir -p /etc/ostree
    if ! awk '
        /^\[/ { section = $0 }
        section == "[composefs]" && $0 ~ /^[[:space:]]*enabled[[:space:]]*=/ { print "enabled = verity"; done = 1; next }
        { print }
        END { if (!done) print "[composefs]\nenabled = verity" }
    ' /usr/lib/ostree/prepare-root.conf >/etc/ostree/prepare-root.conf 2>/dev/null; then
        rm -f /etc/ostree/prepare-root.conf "${VERITY_PENDING}"
        return 1
    fi
    return 0
}

refuse_boot() {
    local reasons="$1"
    log "refusing to boot: ${reasons}"
    plymouth quit 2>/dev/null || true
    cat >/dev/console <<EOF

  BlossomOS integrity mode is on, and the system about to boot is not an
  unmodified, signature-verified BlossomOS image (${reasons}).

  Booting it is refused. The machine powers off in 60 seconds; on the next
  start the boot menu appears, where you can pick the previous entry, or
  press 'e' and remove blossomos.integrity=1 to boot this one anyway.
  To turn integrity mode off for good, run 'adjust integrity off'.

EOF
    sleep 60
    exit 1
}

measure() {
    local ostree_arg deploy origin csum ref unlocked modified digest signature mode gate reasons measured cfs verity
    mkdir -p "${STATE_DIR}"

    ostree_arg="$(tr ' ' '\n' </proc/cmdline | sed -n 's/^ostree=//p' | tail -n1)"
    if [[ -z "${ostree_arg}" ]]; then
        # Live ISO or anything else that isn't an ostree deployment
        echo "OSTREE=no" >"${STATE_DIR}/initrd.env"
        return 0
    fi

    deploy="$(readlink -f "/sysroot${ostree_arg}")"
    origin="${deploy}.origin"
    csum="$(basename "${deploy}")"
    csum="${csum%.*}"

    ref="$(sed -n 's/^container-image-reference=//p' "${origin}" 2>/dev/null | head -n1)"
    unlocked="$(sed -n 's/^unlocked=//p' "${origin}" 2>/dev/null | head -n1)"
    unlocked="${unlocked:-none}"
    modified="$(local_modifications "${origin}" 2>/dev/null)"
    modified="${modified:-none}"
    digest="$(ostree --repo=/sysroot/ostree/repo show --print-metadata-key=ostree.manifest-digest "${csum}" 2>/dev/null | tr -d "'")"
    digest="${digest:-none}"

    signature=unsigned
    signed_blossomos_origin "${ref}" && signature=signed

    mode=off
    integrity_mode && mode=enforcing

    reasons=()
    [[ "${signature}" == signed ]] || reasons+=("image not signature-verified")
    [[ "${unlocked}" == none ]] || reasons+=("/usr unlocked (${unlocked})")
    [[ "${modified}" == none ]] || reasons+=("locally modified (${modified})")
    [[ "${digest}" == none ]] && reasons+=("no image manifest digest")
    gate=pass
    [[ ${#reasons[@]} -eq 0 ]] || gate=fail

    # Not for a boot the gate refuses: it never comes up, and its pending
    # marker would turn fs-verity off on the next boot.
    verity=off
    if [[ "${mode}" != enforcing || "${gate}" != fail ]]; then
        enforce_verity "${deploy}" && verity=enforced
        # fs-verity required some other way (by hand in prepare-root.conf or
        # on the kernel command line): at least repair what would make /usr
        # unreadable
        if [[ "${verity}" != enforced ]]; then
            case "$(requested_composefs_mode)" in
                verity|signed) repair_verity "${deploy}" ;;
            esac
        fi
        sysroot_restore
    fi
    cfs="$(composefs_digest "${deploy}")"

    measured=yes
    for word in \
        "blossomos-integrity:v2" \
        "blossomos-image:${ref:-none}" \
        "blossomos-manifest-digest:${digest}" \
        "blossomos-signature:${signature}" \
        "blossomos-usr:${unlocked}" \
        "blossomos-modified:${modified}" \
        "blossomos-composefs:${cfs}" \
        "blossomos-verity:${verity}" \
        "blossomos-mode:${mode}" \
        "blossomos-gate:${gate}"; do
        extend "${word}" || measured=no
    done
    # --graceful turns a missing TPM into success, so check for one and for
    # the measurement log as well
    [[ -e /dev/tpmrm0 || -e /dev/tpm0 ]] || measured=no
    [[ -s /run/log/systemd/tpm2-measure.log ]] || measured=no

    cat >"${STATE_DIR}/initrd.env" <<EOF
OSTREE=yes
IMAGE=${ref}
COMMIT=${csum}
MANIFEST_DIGEST=${digest}
SIGNATURE=${signature}
USR=${unlocked}
MODIFIED=${modified}
COMPOSEFS=${cfs}
VERITY=${verity}
MODE=${mode}
GATE=${gate}
MEASURED=${measured}
EOF

    if [[ "${mode}" == enforcing && "${gate}" == fail ]]; then
        local IFS=';'
        refuse_boot "${reasons[*]}"
    fi
    return 0
}

case "${1:-}" in
    measure)
        measure
        exit 0
        ;;
    *)
        echo "usage: $0 measure" >&2
        exit 0
        ;;
esac
