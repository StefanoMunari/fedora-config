#!/usr/bin/env bash
#
# Read-only post-upgrade check. Changes nothing: prints what still
# needs attention after `dnf system-upgrade reboot`.
#
# Usage: ./fedora-upgrade-check.sh
set -uo pipefail

section() { printf '\n== %s\n' "$*"; }

REL="$(rpm -E %fedora)"
KVER="$(uname -r)"

section "Release / kernel"
cat /etc/fedora-release
echo "Running kernel: $KVER"
if rpm -qf "/usr/lib/modules/$KVER/vmlinuz" &>/dev/null; then
    [[ "$KVER" == *".fc$REL."* ]] ||
        echo "WARN: running kernel is not an F$REL build"
else
    echo "NOTE: running a custom (non-RPM) kernel"
fi
echo "GRUB default: $(sudo grubby --default-kernel)"

section "Kernels in /boot"
for f in /boot/vmlinuz-*; do
    v="${f#/boot/vmlinuz-}"
    [[ "$v" == 0-rescue-* ]] && continue
    if rpm -qf "/usr/lib/modules/$v/vmlinuz" &>/dev/null; then
        echo "  rpm     $v"
    else
        echo "  custom  $v"
    fi
done
df -h /boot | tail -1

section "Packages from older releases (fc<$REL)"
rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' |
    awk -v r="$REL" 'match($0, /\.fc[0-9]+/) {
        if (substr($0, RSTART + 3, RLENGTH - 3) + 0 < r) print "  " $0 }' |
    sort

section "Extras (not in any enabled repo)"
dnf repoquery --extras 2>/dev/null | sed 's/^/  /'

section "Duplicates"
dnf repoquery --duplicates 2>/dev/null | sed 's/^/  /'

section "Retired packages (remove-retired-packages)"
if command -v remove-retired-packages &>/dev/null; then
    echo "  run: remove-retired-packages $((REL - 1))"
else
    echo "  not installed: sudo dnf install remove-retired-packages"
fi

section "Config files to merge (.rpmnew/.rpmsave)"
sudo find /etc \( -name '*.rpmnew' -o -name '*.rpmsave' \) 2>/dev/null |
    sed 's/^/  /'
command -v rpmconf &>/dev/null ||
    echo "  rpmconf not installed: sudo dnf install rpmconf"

section "Leftover system-upgrade data"
sudo dnf system-upgrade log 2>/dev/null | tail -3
for d in /var/lib/system-upgrade /var/cache/libdnf5/system-upgrade; do
    sudo test -e "$d" && echo "  $d present: sudo dnf system-upgrade clean"
done

section "NVIDIA kmod for running kernel"
if rpm -q akmod-nvidia &>/dev/null; then
    [[ -n "$(rpm -qa "kmod-nvidia-$KVER*")" ]] ||
        echo "  WARN: no kmod-nvidia for $KVER (akmods --force)"
    [[ -d /sys/module/nvidia ]] && echo "  nvidia loaded" ||
        echo "  WARN: nvidia module not loaded"
else
    echo "  akmod-nvidia not installed"
fi

section "Failed units"
systemctl --failed --no-legend
systemctl --user --failed --no-legend

section "dnf check"
sudo dnf check

section "Pending updates"
sudo dnf check-upgrade --refresh -q
rc=$?
(( rc == 0 )) && echo "  none"
(( rc == 100 )) && echo "  updates available: sudo dnf upgrade"

section "Errors this boot"
journalctl -b -p err --no-pager -q | tail -20
