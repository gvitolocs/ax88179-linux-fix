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

echo
echo "=== Driver currently bound to the 0b95:1790 adapter ==="
bound="none (device not on the bus)"
for d in /sys/bus/usb/devices/*; do
  [[ -r "${d}/idVendor" && -r "${d}/idProduct" ]] || continue
  vid="$(tr -d '[:space:]' < "${d}/idVendor")"
  pid="$(tr -d '[:space:]' < "${d}/idProduct")"
  if [[ "$vid" == "0b95" && "$pid" == "1790" ]]; then
    bound="none (no driver bound)"
    for net_dir in "${d}"/*:*/net/*; do
      [[ -d "$net_dir" ]] || continue
      drv="$(readlink -f "${net_dir%/*/*}/driver" 2>/dev/null || true)"
      if [[ -n "$drv" ]]; then bound="$(basename "$drv")"; else bound="unknown (driver link unreadable)"; fi
      break
    done
    break
  fi
done
echo "driver=${bound}"

# --- shared state: is vendor mode forced, per kernel ---
# A missing vendor module is only a problem when something forces vendor mode (the
# in-kernel ax88179_178a is off and the device is pushed into vendor mode). Vendor
# mode is forced if the rule is in /etc, or baked into that kernel's boot image.
# Errors are collected from every section and reported once at the end so one
# failure does not hide the next section.
ERRORS=()
ETC_VENDOR=0
[[ -e /etc/udev/rules.d/50-ax_usb_nic.rules ]] && ETC_VENDOR=1
HAVE_LSINITRAMFS=0
command -v lsinitramfs >/dev/null 2>&1 && HAVE_LSINITRAMFS=1
declare -A IMG_RULE IMG_BLACKLIST
if (( HAVE_LSINITRAMFS )); then
  for img in /boot/initrd.img-*; do
    [[ -e "$img" ]] || continue
    kver="$(basename "$img")"; kver="${kver#initrd.img-}"
    listing="$(lsinitramfs "$img" 2>/dev/null || true)"
    if grep -q '50-ax_usb_nic.rules' <<<"$listing"; then IMG_RULE["$kver"]=1; else IMG_RULE["$kver"]=0; fi
    if grep -q 'ax_usb_nic_blacklist.conf' <<<"$listing"; then IMG_BLACKLIST["$kver"]=1; else IMG_BLACKLIST["$kver"]=0; fi
  done
fi

echo
echo "=== Per-kernel ax_usb_nic module check ==="
for kdir in /lib/modules/*/; do
  kver="$(basename "$kdir")"
  if find "$kdir" -name 'ax_usb_nic.ko*' -print 2>/dev/null | grep -q .; then
    echo "OK ${kver}"
    continue
  fi
  echo "MISSING ${kver}"
  forced=()
  (( ETC_VENDOR )) && forced+=("/etc/udev/rules.d/50-ax_usb_nic.rules")
  [[ "${IMG_RULE[$kver]:-0}" == 1 ]] && forced+=("the boot image for ${kver}")
  if (( ${#forced[@]} > 0 )); then
    ERRORS+=("ax_usb_nic module MISSING for ${kver} but vendor mode is forced (${forced[*]}); this kernel boots with NO network")
  else
    echo "INFO ${kver}: no ax_usb_nic module; vendor mode is not forced, an in-kernel driver is used"
  fi
done

echo
echo "=== Boot images ==="
if (( ! HAVE_LSINITRAMFS )); then
  echo "lsinitramfs not available; skipping boot image checks"
else
  yesno() { [[ "$1" == 1 ]] && echo yes || echo no; }
  for img in /boot/initrd.img-*; do
    [[ -e "$img" ]] || continue
    kver="$(basename "$img")"; kver="${kver#initrd.img-}"
    rule="${IMG_RULE[$kver]:-0}"; bl="${IMG_BLACKLIST[$kver]:-0}"
    has_mod=1
    find "/lib/modules/${kver}" -name 'ax_usb_nic.ko*' -print 2>/dev/null | grep -q . || has_mod=0
    echo "kernel ${kver}: 50-ax_usb_nic.rules=$(yesno "$rule") ax_usb_nic_blacklist.conf=$(yesno "$bl")"
    # image forces vendor mode at early boot but the module is absent for it
    if [[ "$rule" == 1 && "$has_mod" == 0 ]]; then
      ERRORS+=("boot image for ${kver} forces vendor mode but ${kver} has no ax_usb_nic module; fix: sudo update-initramfs -u -k ${kver}")
    fi
    # image and /etc disagree about the vendor-mode rule
    if [[ "$rule" != "$ETC_VENDOR" ]]; then
      ERRORS+=("boot image for ${kver} and /etc disagree on the vendor-mode rule (image=$(yesno "$rule"), /etc=$(yesno "$ETC_VENDOR")); fix: sudo update-initramfs -u -k ${kver}")
    fi
  done
fi

echo
if (( ${#ERRORS[@]} > 0 )); then
  for e in "${ERRORS[@]}"; do echo "ERROR: ${e}" >&2; done
  exit 1
fi
echo "verify.sh: all checks passed"
