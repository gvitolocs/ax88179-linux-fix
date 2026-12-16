#!/usr/bin/env bash
set -euo pipefail

# Diagnostic & verification script for ASIX AX88179 (0b95:1790) hosts.

echo "=== Kernel & USB Enumeration ==="
uname -a
lsusb -d 0b95:1790 || lsusb -d 0b95: || echo "No ASIX USB NIC detected"
lsusb -t || true

echo
echo "=== USB Device Details (bcdDevice distinguishes AX88179 0x0100 vs AX88179A/B 0x0200) ==="
lsusb -v -d 0b95:1790 2>/dev/null | grep -E "idVendor|idProduct|bcdDevice|iProduct|bConfigurationValue|MaxPower" || true

echo
echo "=== Loaded ASIX Modules & Parameters ==="
lsmod | grep -E "ax_usb_nic|ax88179|cdc_ncm|usbnet" || true
if [[ -r /sys/module/ax_usb_nic/parameters/disable_flow_ctrl ]]; then
  echo "ax_usb_nic.disable_flow_ctrl=$(cat /sys/module/ax_usb_nic/parameters/disable_flow_ctrl)"
fi
if [[ -r /sys/module/usbcore/parameters/autosuspend ]]; then
  echo "usbcore.autosuspend=$(cat /sys/module/usbcore/parameters/autosuspend)"
fi

echo
echo "=== Interface Driver, Offloads, Pause & Power State ==="
ETHTOOL="$(command -v ethtool || echo /usr/sbin/ethtool)"
for d in /sys/bus/usb/devices/*; do
  [[ -r "${d}/idVendor" && -r "${d}/idProduct" ]] || continue
  if [[ "$(tr -d '[:space:]' < "${d}/idVendor")" == "0b95" ]]; then
    echo "USB sysfs: ${d} power/control=$(cat "${d}/power/control" 2>/dev/null || echo '?') autosuspend_delay_ms=$(cat "${d}/power/autosuspend_delay_ms" 2>/dev/null || echo '?')"
    for net_dir in "${d}"/*:*/net/*; do
      [[ -d "$net_dir" ]] || continue
      iface="$(basename "$net_dir")"
      echo "--- Interface: ${iface} ---"
      ip -br addr show "$iface" || true
      if [[ -x "$ETHTOOL" ]]; then
        "$ETHTOOL" -i "$iface" 2>/dev/null || true
        "$ETHTOOL" -a "$iface" 2>/dev/null || echo "(pause parameters unsupported by current driver)"
        "$ETHTOOL" -k "$iface" 2>/dev/null | grep -E "rx-checksumming|tx-checksumming|scatter-gather|tcp-segmentation-offload|generic-segmentation-offload" || true
      fi
    done
  fi
done

echo
echo "=== Watchdog Timer Status ==="
systemctl status nespc-nic-watchdog.timer --no-pager 2>/dev/null || echo "nespc-nic-watchdog.timer not installed"
