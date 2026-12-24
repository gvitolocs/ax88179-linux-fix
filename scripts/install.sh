#!/usr/bin/env bash
set -euo pipefail

# One-command installer for the AX88179 stability kit:
#   - Hardened udev rules + /usr/local/sbin/nespc-nic-tune
#   - Escalating watchdog + systemd timer (30s interval)
#   - Modprobe stability options
#   - Optional: --with-dkms to build & install patched ASIX v4.1.0 ax_usb_nic via DKMS

WITH_DKMS=0
for arg in "$@"; do
  case "$arg" in
    --with-dkms) WITH_DKMS=1 ;;
    -h|--help)
      echo "Usage: sudo $0 [--with-dkms]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: run as root (sudo $0)" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

echo "==> Installing tuning script and escalating watchdog..."
install -m 0755 "${REPO_ROOT}/scripts/nespc-nic-tune" /usr/local/sbin/nespc-nic-tune
install -m 0755 "${REPO_ROOT}/scripts/nespc-nic-watchdog" /usr/local/sbin/nespc-nic-watchdog

echo "==> Installing udev rules and modprobe configuration..."
install -m 0644 "${REPO_ROOT}/udev/99-ax88179-stability.rules" /etc/udev/rules.d/99-ax88179-stability.rules
install -m 0644 "${REPO_ROOT}/modprobe/ax88179-stability.conf" /etc/modprobe.d/ax88179-stability.conf

# These rules/modprobe files are also baked into the initramfs, so rebuild the boot
# images for them to apply at early boot. Remember a failure: the install itself is
# otherwise fine and continues, but the script must end non-zero with the exact
# command to run by hand as its last line.
INITRAMFS_FAILED=0
if command -v update-initramfs >/dev/null 2>&1; then
  update-initramfs -u -k all \
    || { echo "WARNING: update-initramfs -u -k all failed; boot images still hold the OLD rules." >&2; INITRAMFS_FAILED=1; }
fi

echo "==> Installing systemd watchdog service, boot guard, and timer..."
install -m 0644 "${REPO_ROOT}/systemd/nespc-nic-watchdog.service" /etc/systemd/system/nespc-nic-watchdog.service
install -m 0644 "${REPO_ROOT}/systemd/nespc-nic-watchdog.timer" /etc/systemd/system/nespc-nic-watchdog.timer
install -m 0644 "${REPO_ROOT}/systemd/nespc-nic-boot-guard.service" /etc/systemd/system/nespc-nic-boot-guard.service

udevadm control --reload-rules
systemctl daemon-reload
systemctl enable --now nespc-nic-watchdog.timer
systemctl enable nespc-nic-boot-guard.service

# Immediately tune any currently attached AX88179 interface
for d in /sys/bus/usb/devices/*; do
  [[ -r "${d}/idVendor" && -r "${d}/idProduct" ]] || continue
  if [[ "$(tr -d '[:space:]' < "${d}/idVendor")" == "0b95" ]] && \
     [[ "$(tr -d '[:space:]' < "${d}/idProduct")" =~ ^(1790|178a)$ ]]; then
    for net_dir in "${d}"/*:*/net/*; do
      if [[ -d "$net_dir" ]]; then
        /usr/local/sbin/nespc-nic-tune "$(basename "$net_dir")" || true
      fi
    done
  fi
done

if (( WITH_DKMS == 1 )); then
  "${REPO_ROOT}/scripts/install-asix-dkms.sh"
fi

echo "==> Installation complete. Run ./scripts/verify.sh to inspect live NIC state."

if (( INITRAMFS_FAILED == 1 )); then
  echo "Boot images were NOT rebuilt; the new udev/modprobe files are inactive at early" >&2
  echo "boot until you run, as the last line below:" >&2
  echo "sudo update-initramfs -u -k all"
  exit 1
fi
