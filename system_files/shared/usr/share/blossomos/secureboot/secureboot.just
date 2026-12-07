export JUST_JUSTFILE := justfile()

enroll-mok:
    #!/usr/bin/env bash
    sudo mokutil --import /usr/share/blossomos/secureboot/blossomos-secureboot.der
enroll-ublue:
    #!/usr/bin/env bash
    curl -fLo /tmp/akmods-ublue.der https://github.com/ublue-os/akmods/raw/refs/heads/main/certs/public_key.der
    sudo mokutil --import /tmp/akmods-ublue.der
