# BlossomOS integrity and remote attestation

This describes what BlossomOS guarantees about a running system, and how
software that needs to trust it (for example a game's anti-cheat) can check
those guarantees, locally or remotely with a TPM quote.

It answers three questions:

1. Is the booted image a signed BlossomOS image?
2. Can an unsigned image boot?
3. Is `/usr` unlocked, overlaid or otherwise modified?

## What is enforced

| | Always | Integrity mode (`blossomos.integrity=1`, default on new installs) |
|---|---|---|
| Updates and image switches require a valid cosign signature | ✅ (`ostree-image-signed:` origin, `containers-policy.json`) | ✅ |
| Installer refuses to install an image without a valid signature | ✅ | ✅ |
| Booted image, signature state, `/usr` state and layering are recorded in TPM PCR 15 | ✅ (if a TPM is present) | ✅ |
| Boot is refused for unsigned, unlocked (`hotfix`) or layered deployments | | ✅ |
| rpm-ostree layering and overrides are locked | | ✅ |

Integrity mode is on by default for systems installed from an ISO that
includes this, as long as the installed image has the boot gate and a
signature-enforced origin (the installer checks both). Existing installs can
turn it on with `adjust integrity on`. Either way, `adjust integrity off`
turns it off again; software that checks integrity will then treat the
system as untrusted.

While integrity mode is on, rpm-ostree layering and overrides are locked
(`LockLayering=true` in `/etc/rpm-ostreed.conf`, kept in place at every boot
by `blossomos-integrity-lock-layering.service`), since the boot gate would
refuse the resulting deployment anyway. Use distrobox (`adjust pkglayer`) or
Flatpak instead, or turn integrity mode off.

## Components

- **Image signing** (`build.sh`): every pushed digest gets a classic cosign
  signature (`sha256-<digest>.sig`, what podman/skopeo/bootc check) and a
  cosign 3 bundle, both made with the key whose public half is `cosign.pub`.
  Both are also recorded in the public Sigstore transparency log (Rekor),
  permanently, which is what lets a plain `cosign verify --key cosign.pub`
  succeed. Installed systems and `blossomos-integrity` only check the key and
  don't need the log entry.
- **Signature policy** (`build_files/base/16-integrity.sh`,
  `/etc/containers/policy.json`, `/etc/containers/registries.d/blossomos.yaml`):
  `registry.blossomos.org/blossom/image` and `image-dev` require a signature
  from `/usr/lib/blossomos/integrity/cosign.pub`; the default is `reject` with
  explicit accept-anything entries for every transport so other registries
  keep working.
- **Origin migration** (`blossomos-signed-origin.timer`): moves installs from
  `ostree-unverified-registry:` to `ostree-image-signed:` once a classic
  signature is available for their image. `adjust devmode toggle` switches
  with enforcement too.
- **Installer** (ISO repository): verifies the signature of the digest it
  actually installed, aborts the install otherwise, and sets up the signed
  origin.
- **Initramfs module** (`98blossomos-integrity`): the initramfs is part of the
  signed image and measured by GRUB into PCR 9, so what it records can be
  trusted. It measures the deployment into PCR 15 and gates the boot in
  integrity mode. systemd-pcrextend only measures by itself on UKI boots, so
  the module sets `SYSTEMD_FORCE_MEASURE=1` under shim + GRUB; without it
  PCR 15 stayed empty and no `tpm2-measure.log` was written.
- **fs-verity enforcement** (same initramfs module, see *Sealed /usr*
  below): decides per boot whether composefs requires fs-verity, repairs
  missing fs-verity first and falls back to booting without it rather than
  leaving `/usr` unreadable.
- **Reference values** (`build_files/shared/integrity-manifest.py`): attached
  to every digest as a cosign attestation of type
  `https://blossomos.org/integrity/v1`.
- **`blossomos-integrity`**: local status (`check`), TPM quotes (`attest`,
  `activate`), signature verification and policy maintenance.

## Local check

```sh
blossomos-integrity check --json        # exit code 0 = trusted
blossomos-integrity check --online      # also re-verify the digest's signature
```

`trusted` is true only with no `reasons`. Possible reasons:
`secure-boot-disabled`, `kernel-lockdown-off`, `no-tpm`,
`image-origin-not-signature-verified`, `image-not-from-blossomos`,
`signature-policy-missing`, `image-digest-signature-invalid`,
`usr-unlocked`, `usr-layered`, `ld-so-preload`, `integrity-mode-off`,
`boot-not-measured`, `boot-gate-not-passed`.

A local check is only as honest as the kernel and root user it runs under.
Anything that must hold against the machine's owner needs the remote
attestation below.

## Remote attestation

As root on the client, with a nonce chosen by the verifier:

```sh
blossomos-integrity attest --nonce <hex> --out <dir>
```

The bundle contains:

| File | Content |
|---|---|
| `ek.pem`, `ek.crt` | Endorsement key and, if the TPM has one, its vendor certificate |
| `ak.pem`, `ak.name` | Attestation key (ECC P-256, persistent handle `0x81000b10`) |
| `quote.msg`, `quote.sig`, `quote.pcrs` | `TPM2_Quote` over SHA-256 PCRs 0-15 with the nonce |
| `tcg-eventlog.bin` | Firmware/shim/GRUB event log (PCRs 0-9, 14) |
| `systemd-tpm2-measure.log` | systemd's JSON-SEQ event log, holds the PCR 15 events |
| `status.json` | `blossomos-integrity check --json` at quote time (informational) |

The first time a verifier sees an attestation key it should bind it to the EK
with `TPM2_MakeCredential`; the client answers with
`blossomos-integrity activate --credential <blob> --secret-out <file>`.

### Verifier procedure

1. Trust the TPM: check `ek.crt` against TPM vendor roots and bind `ak.pem`
   to the EK via MakeCredential/ActivateCredential.
2. Check `quote.sig` with `ak.pem`, the nonce, and that the quoted PCR digest
   matches `quote.pcrs`.
3. Replay `tcg-eventlog.bin` against PCRs 0-9 and 14:
   - PCR 7: Secure Boot enabled, and the db/MokList contain the BlossomOS
     key (`secureboot.der`) and nothing unexpected.
   - PCR 4/9: the loaded kernel and initramfs match `kernels[]` of the image
     attestation below. The initramfs is what enforces everything else.
   - PCR 8: the kernel command line (GRUB records it). Check for
     `blossomos.integrity=1` and no `lockdown=none`, `init=`, `rd.break`
     or similar.
4. Replay `systemd-tpm2-measure.log` against PCR 15. BlossomOS writes these
   events, in this order, once per boot:

   ```
   blossomos-integrity:v2
   blossomos-image:<origin, e.g. ostree-image-signed:docker://registry.blossomos.org/blossom/image:main>
   blossomos-manifest-digest:<sha256:...>
   blossomos-signature:signed|unsigned
   blossomos-usr:none|hotfix|development|transient
   blossomos-modified:none|<comma separated: packages,overrides,modules,initramfs,initramfs-etc>
   blossomos-composefs:<fs-verity digest of the composefs image mounted as /usr>|none
   blossomos-verity:enforced|off
   blossomos-mode:enforcing|off
   blossomos-gate:pass|fail
   ```

   Require `signature:signed`, `usr:none`, `modified:none`,
   `mode:enforcing` and `gate:pass`; for a sealed `/usr` also
   `verity:enforced` and a `composefs` digest equal to the attestation's.
   Older images write `blossomos-integrity:v1` without the two composefs
   events. Later userspace extends of PCR 15 may follow the gate event.
5. Fetch the image attestation for the measured manifest digest and verify it
   with `cosign.pub`:

   ```sh
   cosign verify-attestation --key cosign.pub --insecure-ignore-tlog=true \
       --type https://blossomos.org/integrity/v1 \
       registry.blossomos.org/blossom/image@<digest>
   ```

   Its `kernels[]` are the reference values for step 3, its `composefs` the
   expected digest of step 4.

The licensing service implements this procedure (licensing repository,
`verifier/`), with the license protocol on top.

## Sealed /usr (fs-verity)

`blossomos-integrity enable-verity` turns on fs-verity for every ostree
object and composefs image (`ostree admin post-copy`), makes ostree add it to
new objects (`ex-integrity.fsverity`), checks that nothing was missed and
test-mounts every deployment with fs-verity required, and only then writes
`/sysroot/ostree/repo/blossomos-verity`. On each boot after that, the
initramfs writes `/etc/ostree/prepare-root.conf` in the initramfs with
`[composefs] enabled = verity` for that boot: ostree-prepare-root then
refuses any `/usr` file whose content doesn't match the composefs image, and
the composefs image itself can't be changed. Its digest is measured into
PCR 15 and is part of the image's signed reference values (build.sh computes
it by deploying the pushed digest), so the whole of `/usr` is tied to the
signed image.

One object without fs-verity is enough to make its file under `/usr`
unreadable (`EIO`) and the boot dies right after switch-root, at
`/sbin/init`. So the initramfs only requires fs-verity when it's safe, and
otherwise boots without it (`verity:off`, which a remote verifier rejects,
but the machine comes up):

1. Every object the deployment's composefs image references must exist
   (`composefs-info missing-objects`). Objects without fs-verity, for
   example ones an update wrote without it, get it now
   (`fsverity enable`; a boot with many of them takes a few minutes), and
   `ex-integrity.fsverity` is set again if it went missing.
2. The composefs image is test-mounted with fs-verity required and the files
   a boot reads first (systemd, the dynamic loader, libc, bash) must read.
3. Before handing over it writes `blossomos-verity-pending`.
   `blossomos-verity-confirm.service` removes it once `multi-user.target` is
   reached. If the next boot still finds it, the enforcing boot never came
   up: the initramfs removes the stamp, records why in
   `blossomos-verity-failed` and boots without fs-verity. A machine that
   fails to boot with fs-verity therefore recovers by being switched on
   again; `blossomos-integrity check` shows `turned off: ...` until
   `enable-verity` is run again. An enforcing boot that is interrupted
   before `multi-user.target` (power loss) turns it off too.
4. A boot the integrity gate refuses never enforces fs-verity, so its
   poweroff doesn't count as a failed verity boot.

`blossomos-integrity disable-verity` stops requiring fs-verity from the next
boot on. Without a bootable system, deleting
`/sysroot/ostree/repo/blossomos-verity` from a rescue shell does the same.
The objects keep their fs-verity either way; that can't be undone and is
harmless.

If fs-verity is required some other way (by hand in `prepare-root.conf` or
with `ostree.prepare-root.composefs=` on the kernel command line), the
initramfs still repairs missing fs-verity (step 1), but can't fall back.

This is per device and never part of the boot gate: a machine without the
stamp (not migrated, or on a file system without fs-verity such as ext4
without the `verity` feature or xfs) boots exactly as before and measures
`verity:off`. btrfs, the default for new installs, supports it online.

## Limitations

- Without `enable-verity`, `/usr` is not sealed on disk: root can modify
  ostree objects or boot a hand-made deployment with a forged origin, which
  a remote verifier only catches through the composefs digest. With it, the
  content of `/usr` can't change, but root can still mount over it, run code
  from `/var`, `/tmp` or a home directory, or exploit the kernel after boot;
  none of that is measured. Remote attestation proves what booted, not
  everything that runs.
- `/etc` is writable by root and not measured.
- The kernel is BlossomOS' own build, signed with BlossomOS' key. A verifier
  has to decide to trust that key; it can't rely on Microsoft's or Fedora's
  signing alone.
- Hardware attacks (DMA devices, a hypervisor underneath) need IOMMU
  settings and physical-TPM checks outside the scope of this document.
