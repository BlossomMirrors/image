#!/usr/bin/bash
set -eou pipefail

TAG="${1:-latest}"
VARIANT="${2:-generic}"

if [[ "${TAG}" == "--help" || "${TAG}" == "-h" ]]; then
    echo "Usage: $0 [main|latest|prerelease] [generic|nvidia|nvidia-legacy]"
    echo ""
    echo "Arguments:"
    echo "  main|latest|prerelease           Registry tag prefix (default: latest)"
    echo "  generic|nvidia|nvidia-legacy     Hardware variant (default: generic)"
    echo ""
    echo "Always builds both base and dx images. Resulting tags:"
    echo "  latest                 registry.blossomos.org/blossom/image-dev:latest"
    echo "  latest                 registry.blossomos.org/blossom/image-dev:latest-dx"
    echo "  latest nvidia          registry.blossomos.org/blossom/image-dev:latest-nvidia"
    echo "  latest nvidia          registry.blossomos.org/blossom/image-dev:latest-nvidia-dx"
    echo "  latest nvidia-legacy   registry.blossomos.org/blossom/image-dev:latest-nvidia-legacy"
    echo "  latest nvidia-legacy   registry.blossomos.org/blossom/image-dev:latest-nvidia-legacy-dx"
    echo "  main                   registry.blossomos.org/blossom/image:main"
    echo "  main                   registry.blossomos.org/blossom/image:main-dx"
    echo "  main nvidia            registry.blossomos.org/blossom/image:main-nvidia"
    echo "  main nvidia            registry.blossomos.org/blossom/image:main-nvidia-dx"
    echo "  main nvidia-legacy     registry.blossomos.org/blossom/image:main-nvidia-legacy"
    echo "  main nvidia-legacy     registry.blossomos.org/blossom/image:main-nvidia-legacy-dx"
    echo "  prerelease             registry.blossomos.org/blossom/image:prerelease"
    echo "  prerelease             registry.blossomos.org/blossom/image:prerelease-dx"
    echo "  prerelease nvidia      registry.blossomos.org/blossom/image:prerelease-nvidia"
    echo "  prerelease nvidia      registry.blossomos.org/blossom/image:prerelease-nvidia-dx"
    echo "  prerelease nvidia-legacy registry.blossomos.org/blossom/image:prerelease-nvidia-legacy"
    echo "  prerelease nvidia-legacy registry.blossomos.org/blossom/image:prerelease-nvidia-legacy-dx"
    exit 0
fi

if [[ "${TAG}" != "main" && "${TAG}" != "latest" && "${TAG}" != "prerelease" ]]; then
    echo "Usage: $0 [main|latest|prerelease] [generic|nvidia|nvidia-legacy]"
    echo "Error: first argument must be 'main', 'latest', or 'prerelease' (got '${TAG}')"
    exit 1
fi
if [[ "${VARIANT}" != "generic" && "${VARIANT}" != "nvidia" && "${VARIANT}" != "nvidia-legacy" ]]; then
    echo "Usage: $0 [main|latest|prerelease] [generic|nvidia|nvidia-legacy]"
    echo "Error: second argument must be 'generic', 'nvidia', or 'nvidia-legacy' (got '${VARIANT}')"
    exit 1
fi

REGISTRY="${REGISTRY:-registry.blossomos.org}"
REGISTRY_ORG="${REGISTRY_ORG:-blossom}"
REGISTRY_IMAGE="${REGISTRY_IMAGE:-image}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# CI (see .gitlab-ci.yml) points this at podman-ci-wrapper.sh so this job's
# podman calls land in storage isolated from other concurrent build-* jobs
# on the runner. `just build`/`just rechunk` already honor PODMAN via the
# Justfile, so the tag/push calls below must go through it too, or they'd
# tag/push against the default (wrong) podman storage instead of the one
# the image was actually built in.
PODMAN="${PODMAN:-podman}"

# Map variant to Justfile flavor and remote tag suffix
if [[ "${VARIANT}" == "nvidia" ]]; then
    FLAVOR="nvidia-open"
    VARIANT_SUFFIX="-nvidia"
elif [[ "${VARIANT}" == "nvidia-legacy" ]]; then
    FLAVOR="nvidia-legacy"
    VARIANT_SUFFIX="-nvidia-legacy"
else
    FLAVOR="main"
    VARIANT_SUFFIX=""
fi

# Justfile build tag (Fedora stream selection)
BUILD_TAG="latest"

build_and_push() {
    local image="$1"
    local dx_suffix="$2"

    # Derive local image name matching Justfile image_name logic
    if [[ "${FLAVOR}" == "main" ]]; then
        local_name="${image}"
    else
        local_name="${image}-${FLAVOR}"
    fi

    LOCAL_REF="localhost/${local_name}:${BUILD_TAG}"
    REMOTE_TAG="${TAG}${VARIANT_SUFFIX}${dx_suffix}"
    REMOTE_REF="${REGISTRY}/${REGISTRY_ORG}/${REGISTRY_IMAGE}:${REMOTE_TAG}"

    # Digest currently sitting behind the tag, so it can be cleaned up once replaced
    OLD_DIGEST="$(skopeo inspect --format '{{.Digest}}' "docker://${REMOTE_REF}" 2>/dev/null || true)"

    echo "==> Building ${LOCAL_REF} -> ${REMOTE_REF}"
    PUBLISHED_TAG="${REMOTE_TAG}" just build "${image}" "${BUILD_TAG}" "${FLAVOR}"

    # Rechunk against the currently published REMOTE_REF so unchanged layers
    # keep the same digest and neither clients nor the registry accumulate a
    # full new image on every build.
    echo "==> Rechunking ${LOCAL_REF} against ${REMOTE_REF}"
    just rechunk "${image}" "${BUILD_TAG}" "${FLAVOR}" 0 0 "${REMOTE_REF}"
    just load-rechunk "${image}" "${BUILD_TAG}" "${FLAVOR}"

    echo "==> Tagging ${LOCAL_REF} -> ${REMOTE_REF}"
    "${PODMAN}" tag "${LOCAL_REF}" "${REMOTE_REF}"

    echo "==> Pushing ${REMOTE_REF}"
    DIGEST_FILE="$(mktemp)"
    "${PODMAN}" push --digestfile "${DIGEST_FILE}" "${REMOTE_REF}"
    DIGEST="$(cat "${DIGEST_FILE}")"
    rm -f "${DIGEST_FILE}"

    REMOTE_DIGEST_REF="${REGISTRY}/${REGISTRY_ORG}/${REGISTRY_IMAGE}@${DIGEST}"
    echo "==> Pushed digest: ${DIGEST}"

    echo "==> Signing ${REMOTE_DIGEST_REF}"
    COSIGN_PASSWORD="" cosign sign --yes --key "${SCRIPT_DIR}/cosign.key" "${REMOTE_DIGEST_REF}"

    # cosign 3 only writes new-format bundles (OCI referrers) by default, and
    # podman/skopeo/bootc can't see those: their signature policy, which
    # installed systems enforce (see build_files/base/16-integrity.sh), only
    # looks for the classic sha256-<digest>.sig tag. Write that one as well and
    # make sure it's there, an image without it can't be updated to.
    echo "==> Signing ${REMOTE_DIGEST_REF} (containers-policy compatible)"
    COSIGN_PASSWORD="" cosign sign --yes --new-bundle-format=false --use-signing-config=false --key "${SCRIPT_DIR}/cosign.key" "${REMOTE_DIGEST_REF}"
    SIG_REF="${REGISTRY}/${REGISTRY_ORG}/${REGISTRY_IMAGE}:${DIGEST/:/-}.sig"
    if ! skopeo inspect --raw "docker://${SIG_REF}" >/dev/null; then
        echo "ERROR: ${SIG_REF} is missing after signing, installed systems would refuse this image" >&2
        exit 1
    fi

    # Reference values for remote attestation (see docs/INTEGRITY.md). The
    # attestation stays out of the public Rekor log (--tlog-upload=false).
    #
    # The composefs digest: deploy the pushed digest into a scratch sysroot
    # the way a client does and measure the composefs image ostree generates.
    # The commit and its composefs image are reproducible from the image
    # digest, so every installed copy of this digest mounts exactly this /usr.
    echo "==> Computing the composefs digest of ${REMOTE_DIGEST_REF}"
    # The deploy unpacks the whole image (~12 GB): keep it off a tmpfs /tmp.
    CFS_DIR="$(mktemp -d -p /var/tmp blossomos-cfs.XXXXXX)"
    trap 'rm -rf "${CFS_DIR}"' EXIT
    COMPOSEFS_DIGEST="$("${PODMAN}" run --rm --privileged --security-opt label=disable \
        --volume "${CFS_DIR}:/work" --entrypoint /usr/bin/bash "${LOCAL_REF}" -c '
            set -euo pipefail
            # ostree makes each deployment root immutable (chattr +i), and the
            # tree is owned by container root: clean up from in here, the host
            # rm cannot.
            trap "chattr -i /work/sr/ostree/deploy/*/deploy/*.0 2>/dev/null || true; rm -rf /work/sr" EXIT
            mkdir -p /work/sr
            ostree admin init-fs --modern /work/sr >/dev/null
            ostree admin os-init --sysroot=/work/sr default >/dev/null
            ostree container image deploy --sysroot /work/sr --stateroot default \
                --imgref "ostree-unverified-registry:'"${REMOTE_DIGEST_REF}"'" >&2
            # Only sealed machines (fs-verity enforced) measure the composefs
            # image, and theirs carries the fs-verity digest of every file.
            # ostree only adds those at deploy time with ex-integrity.fsverity
            # on, which this file system cannot take, so write the image again
            # with checkout --composefs, which always adds them.
            deploy=$(echo /work/sr/ostree/deploy/default/deploy/*.0)
            commit=$(basename "${deploy}" .0)
            cd /work/sr/ostree/repo/tmp
            ostree --repo=/work/sr/ostree/repo checkout --composefs "${commit}" sealed.cfs
            composefs-info measure-file sealed.cfs')"
    rm -rf "${CFS_DIR}"
    if [[ ! "${COMPOSEFS_DIGEST}" =~ ^[0-9a-f]{64}$ ]]; then
        echo "ERROR: could not compute the composefs digest (got '${COMPOSEFS_DIGEST}')" >&2
        exit 1
    fi
    echo "==> composefs digest: ${COMPOSEFS_DIGEST}"

    echo "==> Attesting integrity reference values for ${REMOTE_DIGEST_REF}"
    PREDICATE_DIR="$(mktemp -d)"
    "${PODMAN}" run --rm --network=none --security-opt label=disable \
        --volume "${SCRIPT_DIR}/build_files/shared/integrity-manifest.py:/tmp/integrity-manifest.py:ro" \
        --volume "${PREDICATE_DIR}:/out" \
        --entrypoint /usr/bin/python3 \
        "${LOCAL_REF}" /tmp/integrity-manifest.py \
        --repository "${REGISTRY}/${REGISTRY_ORG}/${REGISTRY_IMAGE}" \
        --digest "${DIGEST}" --tag "${REMOTE_TAG}" --composefs "${COMPOSEFS_DIGEST}" \
        --out /out/predicate.json
    COSIGN_PASSWORD="" cosign attest --yes --key "${SCRIPT_DIR}/cosign.key" \
        --type "https://blossomos.org/integrity/v1" \
        --predicate "${PREDICATE_DIR}/predicate.json" \
        --use-signing-config=false --tlog-upload=false \
        "${REMOTE_DIGEST_REF}"
    rm -rf "${PREDICATE_DIR}"

    echo "==> Done: ${REMOTE_REF} (${DIGEST})"

    # Push and sign succeeded, so the previous digest behind this tag is now
    # dangling. Remove it (and its cosign signature) to keep the registry from
    # accumulating an orphaned image on every rebuild.
    # if [[ -n "${OLD_DIGEST}" && "${OLD_DIGEST}" != "${DIGEST}" ]]; then
    #     OLD_SIG_TAG="${OLD_DIGEST/:/-}.sig"
    #     echo "==> Cleaning up superseded digest: ${OLD_DIGEST}"
    #     skopeo delete "docker://${REGISTRY}/${REGISTRY_ORG}/${REGISTRY_IMAGE}:${OLD_SIG_TAG}" 2>/dev/null || true
    #     skopeo delete "docker://${REGISTRY}/${REGISTRY_ORG}/${REGISTRY_IMAGE}@${OLD_DIGEST}" || true
    # fi
}

build_and_push "blossomos"    ""
build_and_push "blossomos-dx" "-dx"
