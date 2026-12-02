# BlossomOS Image

[![pipeline status](https://dev.blossomos.org/blossom/os/core/image/badges/main/pipeline.svg)](https://dev.blossomos.org/blossom/os/core/image/-/commits/main)

BlossomOS is a Fedora-based bootable container image built on top of [Fedora Kinoite](https://fedoraproject.org/kinoite/) (KDE Plasma).

## Images

`latest` tags are published to `registry.blossomos.org/blossom/image-dev`. `main` and `prerelease` tags are published to `registry.blossomos.org/blossom/image`.

| Tag | Description |
|-----|-------------|
| `:latest` | Base desktop |
| `:latest-nvidia` | NVIDIA open kernel module support (Turing and newer) |
| `:latest-nvidia-legacy` | NVIDIA proprietary driver, 580 LTS branch (Maxwell, Pascal, Volta) |
| `:latest-custom` | Base desktop with the patched BlossomOS kernel (Apple T2 Macs) |
| `:main` | Base desktop (release repo) |
| `:main-nvidia` | NVIDIA (release repo) |
| `:main-nvidia-legacy` | NVIDIA legacy (release repo) |
| `:main-custom` | Patched BlossomOS kernel (release repo) |

All images ship Universal Blue's kernel except `custom`, which ships BlossomOS' own kernel with the Apple T2 (Touch Bar, keyboard) and Mac WiFi patches. Universal Blue's is the one anti-cheat in games like Fortnite accepts.

`latest` tags use the in-development package repo. `main` tags use the stable release repo and are built on manual trigger.

## Repository layout

```
Containerfile.in     # Templated Containerfile (preprocessed per variant via #if defined blocks)
Justfile             # Build, rechunk, and utility recipes
build.sh             # CI entrypoint: build, rechunk, push, and sign all variants for a tag
build_files/
  base/               # Build-time scripts run inside the container (packages, kernel/akmods, etc.)
  shared/             # Scripts shared across variants
system_files/
  shared/             # Runtime system files copied to / in the image
image-versions.yml    # Pinned digests/versions (base image, brew image, etc.)
```

## Building locally

Requires [Just](https://github.com/casey/just), Podman (v4+) or Docker, and `yq`.

```sh
# Build a variant: just build [image] [fedora-tag] [flavor]
just build blossomos latest main
just build blossomos latest nvidia-open
just build blossomos latest nvidia-legacy
just build blossomos latest custom
```

`image` is `blossomos`, `fedora-tag` is `stable`, `latest`, or `beta`, and `flavor` is `main`, `nvidia-open`, `nvidia-legacy`, or `custom`.

To reproduce a full CI build (build, rechunk, tag, push, and cosign-sign every variant for a registry tag), use `./build.sh [main|latest|prerelease] [generic|nvidia|nvidia-legacy|custom]`; this requires registry credentials and the cosign/secure boot signing keys.

## Verification

Images are signed with cosign. Verify with the included public key, for example:

```sh
cosign verify --key cosign.pub registry.blossomos.org/blossom/image:main
```

Installed systems enforce these signatures for updates, and can prove what they booted to a remote verifier with the TPM; see [docs/INTEGRITY.md](docs/INTEGRITY.md).

## License

[Apache 2.0](LICENSE)
