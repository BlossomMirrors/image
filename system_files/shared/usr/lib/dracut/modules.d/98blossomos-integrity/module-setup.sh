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

    # enforce_verity: checks, repairs and test-mounts fs-verity of the
    # deployment before composefs is made to require it
    inst_multiple find head mount mv umount sync wc xargs
    inst_multiple -o fsverity mount.composefs
}
