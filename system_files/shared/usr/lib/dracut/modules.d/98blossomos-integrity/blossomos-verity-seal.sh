#!/usr/bin/bash
# BlossomOS: enable fs-verity on ostree objects before composefs needs it.
#
# With composefs in verity mode ([composefs] enabled = verity|signed in
# prepare-root.conf, or ostree.prepare-root.composefs=verity|signed on the
# kernel command line), ostree-prepare-root mounts /usr with overlayfs
# verity=require. Every file whose backing object in /sysroot/ostree/repo has
# no fs-verity then fails to open with EIO, so the boot dies right after
# switch-root when the kernel can't execute /sbin/init. Objects written before
# verity was turned on never have it.
#
# This runs in the initramfs before ostree-prepare-root and enables fs-verity
# on every object (and deployment composefs image) that lacks it. The first
# run after turning verity on reads the whole repository once and can take a
# few minutes; afterwards it only finds new, unsealed objects. It also turns
# on ex-integrity.fsverity in the repository so ostree writes new objects
# sealed.
#
# This must never fail the boot.

set -uo pipefail

REPO=/sysroot/ostree/repo

log() {
    echo "blossomos-verity-seal: $*" >&2
}

# The effective composefs mode, the way ostree-prepare-root resolves it: the
# kernel argument wins, then the first prepare-root.conf found.
composefs_mode() {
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
                if (enabled == "" ) enabled = "maybe"
                if (signed && enabled != "no" && enabled != "0" && enabled != "false") enabled = "signed"
                print enabled
            }
        ' "${conf}"
        return
    done
    echo maybe
}

# Regular files under the given paths without the fs-verity flag ('V' in
# lsattr). One lsattr process for the whole tree keeps the per-boot check
# down to a few seconds.
unsealed() {
    find "$@" -type f \( -name '*.file' -o -name '.ostree.cfs' \) -print0 2>/dev/null \
        | xargs -0 -r lsattr 2>/dev/null \
        | awk '$1 !~ /V/ { print $2 }'
}

main() {
    local mode was_ro=no count=0 failed=0 f
    [[ -d "${REPO}/objects" ]] || return 0

    mode="$(composefs_mode)"
    case "${mode}" in
        verity|signed) ;;
        *) return 0 ;;
    esac

    if ! command -v fsverity >/dev/null || ! command -v lsattr >/dev/null; then
        log "composefs is in ${mode} mode but fsverity or lsattr is missing from the initramfs"
        return 0
    fi

    if awk '$2 == "/sysroot" { split($4, o, ","); for (i in o) if (o[i] == "ro") found = 1 } END { exit !found }' /proc/mounts; then
        was_ro=yes
        mount -o remount,rw /sysroot || { log "can't remount /sysroot read-write"; return 0; }
    fi

    mapfile -t files < <(unsealed "${REPO}/objects" /sysroot/ostree/deploy/*/deploy)
    if [[ ${#files[@]} -gt 0 ]]; then
        log "enabling fs-verity on ${#files[@]} files, this happens once and can take a few minutes"
        plymouth display-message --text="Preparing verified system files, this can take a few minutes" 2>/dev/null || true
        for f in "${files[@]}"; do
            if fsverity enable "${f}" 2>/dev/null; then
                count=$((count + 1))
            else
                failed=$((failed + 1))
            fi
        done
        plymouth display-message --text="" 2>/dev/null || true
        log "sealed ${count} files, ${failed} failed"
    fi

    # Have ostree seal objects as it writes them from now on
    case "$(ostree --repo="${REPO}" config get ex-integrity.fsverity 2>/dev/null)" in
        yes|true|1) ;;
        *) ostree --repo="${REPO}" config set ex-integrity.fsverity yes 2>/dev/null \
            || log "can't set ex-integrity.fsverity in the repository" ;;
    esac

    sync
    [[ "${was_ro}" == yes ]] && mount -o remount,ro /sysroot
    return 0
}

main
exit 0
