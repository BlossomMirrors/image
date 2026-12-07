# regenerate the grub config
update:
    sudo grub2-mkconfig -o /boot/grub2/grub.cfg

# add a kernel argument, kept across updates (from the next boot)
add-karg karg:
    sudo rpm-ostree kargs --append-if-missing="{{ karg }}"

# remove a kernel argument, kept across updates (from the next boot)
remove-karg karg:
    sudo rpm-ostree kargs --delete-if-present="{{ karg }}"
