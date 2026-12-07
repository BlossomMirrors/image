export JUST_JUSTFILE := justfile()

enroll-mok:
    #!/usr/bin/env bash
    sudo mokutil --import /usr/share/blossomos/secureboot/blossomos-secureboot.der

enroll-ublue:
    #!/usr/bin/env bash
    set -e

    KEY=/usr/share/blossomos/secureboot/akmods-ublue.der
    if [[ ! -f "$KEY" ]]; then
        gum style --foreground 1 "Universal Blue key not found at $KEY"
        exit 1
    fi

    if mokutil --test-key "$KEY" 2>/dev/null | grep -q "already enrolled"; then
        gum style --foreground 2 "The Universal Blue key is already enrolled."
        exit 0
    fi

    gum style --foreground 3 "After the next reboot, choose \"Enroll MOK\" in the blue MOK manager screen and enter the password: universalblue"
    sudo mokutil --timeout -1 || :
    echo -e "universalblue\nuniversalblue" | sudo mokutil --import "$KEY"
    gum style --foreground 2 "Universal Blue key queued for enrollment. Reboot to finish."

# remove every enrolled MOK but Fedora's and Universal Blue's, which games
# with Easy Anti-Cheat refuse to start with
unenroll-extra:
    #!/usr/bin/env bash
    set -euo pipefail

    FLAVOR="$(jq -r '."image-flavor"' /usr/share/ublue-os/image-info.json 2>/dev/null || echo main)"
    if [[ "$FLAVOR" == "custom" || "$FLAVOR" == "nvidia-legacy" ]]; then
        gum style --foreground 1 "This image's kernel or driver is signed with the BlossomOS key, which has to stay enrolled."
        exit 1
    fi

    UBLUE="$(openssl x509 -inform der -in /usr/share/blossomos/secureboot/akmods-ublue.der -noout -fingerprint -sha1)"
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT
    (cd "$TMP" && mokutil --export >/dev/null)

    REMOVE=()
    for der in "$TMP"/MOK-*.der; do
        [[ -e "$der" ]] || continue
        subject="$(openssl x509 -inform der -in "$der" -noout -subject -nameopt oneline)"
        # shim's built-in Fedora CA shows up in the list but isn't a MOK
        [[ "$subject" == *"Fedora Secure Boot CA"* ]] && continue
        [[ "$(openssl x509 -inform der -in "$der" -noout -fingerprint -sha1)" == "$UBLUE" ]] && continue
        echo "${subject#subject=}"
        REMOVE+=("$der")
    done

    if (( ${#REMOVE[@]} == 0 )); then
        gum style --foreground 2 "Only Fedora's and Universal Blue's keys are enrolled."
        exit 0
    fi

    gum confirm "Remove these keys?" || exit 0
    gum style --foreground 3 "After the next reboot, choose \"Delete MOK\" in the blue MOK manager screen and enter the password: blossomos"
    gum style --faint "Run adjust secureboot enroll-mok again before moving to the custom or nvidia-legacy image."
    sudo mokutil --timeout -1 || :
    echo -e "blossomos\nblossomos" | sudo mokutil --delete "${REMOVE[@]}"
    gum style --foreground 2 "Keys queued for removal. Reboot to finish."
