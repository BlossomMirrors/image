#!/usr/bin/bash

echo "::group:: ===$(basename "$0")==="

# Disable uupd from updating distroboxes
sed -i 's|uupd|& --disable-module-distrobox|' /usr/lib/systemd/system/uupd.service

set -eoux pipefail

# Setup Systemd
systemctl enable --force plasmalogin.service
systemctl enable plasma-setup.service
systemctl enable rpm-ostree-countme.service
systemctl disable tailscaled.service
systemctl disable netbird.service
systemctl disable mullvad-daemon.service
systemctl disable mullvad-early-boot-blocking.service
# systemd-oomd's default cgroup pressure thresholds kill foreground apps
# (Plasma, browser tabs) too eagerly under memory pressure before MGLRU's
# working-set protection gets a chance to help. Disable it; the kernel's own
# OOM killer remains as the last resort. The blossomos-oom-focus KWin script
# and its D-Bus activated daemon (/usr/libexec/blossomos/oom-focus) raise the
# oom_score_adj of unfocused app windows so that one picks those first.
systemctl disable systemd-oomd.service
systemctl disable systemd-oomd.socket
# Speed up systemd startup by disabling NetworkManager-wait-online.service
systemctl disable NetworkManager-wait-online.service
# Enable all other neccesary services
systemctl enable brew-setup.service
systemctl enable blossomos-groups.service
systemctl enable blossomos-brcmfmac43602.service
systemctl enable blossomos-grub-migrate.service
systemctl enable blossomos-firewall-migrate.service
systemctl enable ufw.service
# Socket activated, only runs while an application asks for a license check
if [[ -f /usr/lib/systemd/system/blossomos-licensed.socket ]]; then
    systemctl enable blossomos-licensed.socket
fi
systemctl enable polmand.service
systemctl enable blossomos-snapper-setup.service
systemctl enable blossomos-snapper-exclude.service
systemctl enable blossomos-diskspace-guard.service
systemctl enable blossomos-diskspace-reserve.timer
systemctl disable blossomos-recovery-sync.service
systemctl enable blossomos-recovery-sync.timer
systemctl enable blossomos-recovery-sync.path
systemctl enable blossomos-recovery-boot-ok.service
if [[ -f /usr/lib/systemd/system/blossomos-recovery-build.service ]]; then
    systemctl enable blossomos-recovery-build.service
fi
systemctl enable snapper-timeline.timer
systemctl enable snapper-cleanup.timer
systemctl enable blossomos-bootmsg.service
systemctl enable blossomos-factory-reset.service
systemctl enable blossomos-flatpak-overrides.service
systemctl --global enable blossomos-flatpak-overrides-user.service
systemctl --global enable podman-auto-update.timer
systemctl enable input-remapper.service
systemctl enable cups-browsed.service

# dmem cgroup VRAM prioritization for foreground apps (games). No-op without
# a kernel that supports the dmem cgroup controller, see kernel-blossomos'
# cachyos patchset.
systemctl enable dmemcg-booster-system.service
systemctl --global enable dmemcg-booster-user.service

# Enable kAirPods user service for all users
systemctl --global enable kairpodsd.service

# Nuke possible Fedora flatpak repos
systemctl enable flatpak-nuke-fedora.service

# Nothing on this image otherwise runs `flatpak preinstall`, so
# packages.flatpak's preinstall.d entries would never reach machines that
# were already provisioned before an entry was added
# Keep network downloads off the path to graphical.target. Disable the old
# service links as well, so the image does not retain direct boot activation.
systemctl disable flatpak-preinstall.service
systemctl enable flatpak-preinstall.timer
# Keeps preinstall from reinstalling Helium/Thunderbird after the user removes them
systemctl enable blossomos-flatpak-preinstall-migrate.service

# Fedora's atomic desktop preset enables these expensive cache refreshes at
# every boot. Keep the refreshes, but run them after startup instead.
systemctl disable fedora-atomic-desktop-appstream-cache-refresh.service
systemctl disable fedora-atomic-desktop-mandb-update.service
systemctl enable fedora-atomic-desktop-appstream-cache-refresh.timer
systemctl enable fedora-atomic-desktop-mandb-update.timer

# org.kde.KStyle.BlossomUI needs all three of its branches installed at
# once, which preinstall.d can't express (one branch per app id)
systemctl disable blossomos-flatpak-kstyle-branches.service
systemctl enable blossomos-flatpak-kstyle-branches.timer
systemctl disable blossomos-flatpak-gl32.service
systemctl enable blossomos-flatpak-gl32.timer

# disable sunshine service
systemctl --global disable app-dev.lizardbyte.app.Sunshine.service

# Enable the automatic updates by default
systemctl enable rpm-ostreed-automatic.timer

# Fix flatpaks being broken after running usroverlay
systemctl --global enable blossomos-usroverlay-portal.path

# Hide Desktop Files. Hidden removes mime associations
# kbd-layout-viewer5 ships from fcitx5-configtool; its actual config UI
# (org.fcitx.fcitx5-config-qt.desktop) already ships with NoDisplay=true.
# fcitx5-configtool.desktop and org.fcitx.Fcitx5.desktop ship from
# fcitx5-data (a base fcitx5 dependency) with no NoDisplay of their own,
# and would otherwise leak the GTK config tool and the bare IME daemon
# into the launcher alongside the KCM entry.
for file in htop nvtop kbd-layout-viewer5 fcitx5-configtool org.fcitx.Fcitx5; do
    if [[ -f "/usr/share/applications/${file}.desktop" ]]; then
        desktop-file-edit --set-key=Hidden --set-value=true /usr/share/applications/${file}.desktop
    fi
done

systemctl disable flatpak-add-fedora-repos.service

# Remove KCM Updates plugin so it doesn't appear in System Settings
rm -f /usr/lib64/qt6/plugins/plasma/kcms/systemsettings/kcm_updates.so

# NOTE: With isolated COPR installation, most repos are never enabled globally.
# We only need to clean up repos that were enabled during the build process.

# Disable third-party repos
for repo in fedora-multimedia tailscale netbird mullvad fedora-cisco-openh264; do
    if [[ -f "/etc/yum.repos.d/${repo}.repo" ]]; then
        sed -i 's@enabled=1@enabled=0@g' "/etc/yum.repos.d/${repo}.repo"
    fi
done

# Disable hardware:razer repo if it exists
if [[ -f "/etc/yum.repos.d/hardware:razer.repo" ]]; then
    sed -i 's@enabled=1@enabled=0@g' /etc/yum.repos.d/hardware:razer.repo
fi

# Disable Terra repos (installed on F42 and earlier)
for i in /etc/yum.repos.d/terra*.repo; do
    if [[ -f "$i" ]]; then
        sed -i 's@enabled=1@enabled=0@g' "$i"
    fi
done

# Disable all COPR repos (should already be disabled by helpers, but ensure)
for i in /etc/yum.repos.d/_copr:*.repo; do
    if [[ -f "$i" ]]; then
        sed -i 's@enabled=1@enabled=0@g' "$i"
    fi
done

# Disable RPM Fusion repos
for i in /etc/yum.repos.d/rpmfusion-*.repo /usr/share/dnf5/repos.d/rpmfusion-*.repo; do
    if [[ -f "$i" ]]; then
        sed -i 's@enabled=1@enabled=0@g' "$i"
    fi
done

# Disable fedora-coreos-pool if it exists
if [ -f /etc/yum.repos.d/fedora-coreos-pool.repo ]; then
    sed -i 's@enabled=1@enabled=0@g' /etc/yum.repos.d/fedora-coreos-pool.repo
fi

echo "::endgroup::"
