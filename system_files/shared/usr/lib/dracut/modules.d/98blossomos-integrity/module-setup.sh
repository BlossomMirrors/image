#!/usr/bin/bash

check() {
    return 0
}

depends() {
    echo systemd
    return 0
}

install() {
    inst_multiple awk basename cat grep head mkdir readlink sed sleep sort tail touch tr
    # ostree reads the image manifest digest, systemd-pcrextend (plus the
    # tpm2-tss libraries from 90-ublue-luks.conf's tpm2-tss module) measures
    inst_multiple -o ostree plymouth /usr/lib/systemd/systemd-pcrextend
    # composefs-info measures the composefs image, lsattr sees its fs-verity
    # flag (see enforce_verity)
    inst_multiple -o composefs-info lsattr
    inst_simple /usr/lib/blossomos/integrity/signed-repos
    inst_script "$moddir/blossomos-integrity-initrd.sh" /usr/libexec/blossomos-integrity-initrd
    inst_simple "$moddir/blossomos-integrity-measure.service" \
        "$systemdsystemunitdir/blossomos-integrity-measure.service"
    $SYSTEMCTL -q --root "$initdir" add-wants initrd.target blossomos-integrity-measure.service

    # Seals ostree objects with fs-verity before composefs verity mode needs them
    inst_multiple find xargs mount sync
    inst_multiple -o fsverity lsattr
    inst_script "$moddir/blossomos-verity-seal.sh" /usr/libexec/blossomos-verity-seal
    inst_simple "$moddir/blossomos-verity-seal.service" \
        "$systemdsystemunitdir/blossomos-verity-seal.service"
    $SYSTEMCTL -q --root "$initdir" add-wants initrd.target blossomos-verity-seal.service
}
