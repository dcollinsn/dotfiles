#!/usr/bin/env bash
# Recreate the saved CUPS 2.x profiles on Manjaro/Arch, even while offline.
set -Eeuo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=printers/printers.conf
source "$SCRIPT_DIR/printers/printers.conf"

as_root() {
    if (( EUID == 0 )); then "$@"; else sudo "$@"; fi
}
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ -e /etc/manjaro-release || -e /etc/arch-release ]] || die 'this installer supports Manjaro/Arch only'
command -v pacman >/dev/null || die 'pacman is not installed'
command -v systemctl >/dev/null || die 'systemd is not available'
for file in printers/profiles/HP-M607.ppd printers/profiles/HP-4001.ppd printers/printers.conf m607-store-only.sh printers/m607-store-only.ipp printers/m607-validate-storage.ipp; do
    [[ -r "$SCRIPT_DIR/$file" ]] || die "missing saved file: $file"
done
if (( EUID != 0 )); then sudo -v; fi
as_root pacman -S --needed cups cups-filters ipp-usb avahi brlaser
as_root systemctl enable --now cups.service avahi-daemon.service ipp-usb.service

as_root lpadmin -p "$BROTHER_QUEUE" -E -v "$BROTHER_URI" -m "$BROTHER_MODEL" -D 'Brother HL-2270DW' -o printer-is-shared=false
for index in 1 2 3; do
    queue_var="M607_${index}_QUEUE"
    uri_var="M607_${index}_URI"
    as_root lpadmin -p "${!queue_var}" -E -v "${!uri_var}" \
        -P "$SCRIPT_DIR/printers/profiles/HP-M607.ppd" \
        -D "HP LaserJet M607 ($index)" -o printer-is-shared=false
    # Apply quality after importing the PPD; initial import can reset defaults.
    as_root lpadmin -p "${!queue_var}" -o cupsPrintQuality=High -o print-quality-default=5 \
        -o printer-resolution-default=1200dpi -o print-color-mode-default=monochrome
done
for prefix in HP_4001 HP_4001_2 HP_4001_3; do
    queue_var="${prefix}_QUEUE"
    uri_var="${prefix}_URI"
    service_var="${prefix}_SERVICE"
    as_root lpadmin -p "${!queue_var}" -E -v "${!uri_var}" \
        -P "$SCRIPT_DIR/printers/profiles/HP-4001.ppd" -D "${!service_var}" \
        -o printer-is-shared=false -o ColorModel=Gray -o print-color-mode-default=monochrome
done
as_root lpadmin -d "$DEFAULT_QUEUE"

# User defaults override system defaults, so normalize all M607s here too.
user_options() {
    lpoptions -d "$DEFAULT_QUEUE"
    for queue in "$M607_1_QUEUE" "$M607_2_QUEUE" "$M607_3_QUEUE"; do
        lpoptions -p "$queue" -o cupsPrintQuality=High -o print-quality=5 -o printer-resolution=1200dpi
    done
}
if (( EUID == 0 )) && [[ -n ${SUDO_USER:-} && $SUDO_USER != root ]]; then
    sudo -u "$SUDO_USER" -- bash -c \
        'lpoptions -d "$1"; shift; for queue in "$@"; do lpoptions -p "$queue" -o cupsPrintQuality=High -o print-quality=5 -o printer-resolution=1200dpi; done' \
        bash "$DEFAULT_QUEUE" "$M607_1_QUEUE" "$M607_2_QUEUE" "$M607_3_QUEUE"
else
    user_options
fi

as_root install -d /usr/local/bin /usr/local/share/dotfiles-printers/printers
as_root install -m 644 "$SCRIPT_DIR/printers/printers.conf" /usr/local/share/dotfiles-printers/printers/
as_root install -m 644 "$SCRIPT_DIR/printers/m607-store-only.ipp" "$SCRIPT_DIR/printers/m607-validate-storage.ipp" /usr/local/share/dotfiles-printers/printers/
as_root install -m 755 "$SCRIPT_DIR/m607-store-only.sh" /usr/local/bin/m607-store-only
printf '\nInstalled queues (printers may be offline):\n'
lpstat -v "$BROTHER_QUEUE" "$M607_1_QUEUE" "$M607_2_QUEUE" "$M607_3_QUEUE" "$HP_4001_QUEUE" "$HP_4001_2_QUEUE" "$HP_4001_3_QUEUE"
printf '\nDefault: %s\nStore a PDF: m607-store-only document.pdf\n' "$DEFAULT_QUEUE"
