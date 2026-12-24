#!/usr/bin/env bash
set -euo pipefail

# Diagnostic & verification script for ASIX AX88179 (0b95:1790) hosts.

# This script uses associative arrays; refuse to half-run on bash 3.x (macOS /bin/bash).
if (( ${BASH_VERSINFO[0]:-0} < 4 )); then
  echo "verify.sh: needs bash 4 or newer (found ${BASH_VERSION:-unknown})" >&2
  exit 2
fi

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
# A real driver name (not the "none …"/"unknown …" sentinels) means the adapter is
# driven now, on the running kernel, even without ax_usb_nic.
case "$bound" in
  none*|unknown*) BOUND_DRIVER="" ;;
  *) BOUND_DRIVER="$bound" ;;
esac
RUNNING_KERNEL="$(uname -r)"

# --- shared state: is vendor mode forced, per kernel? ---
# Vendor mode can be forced two ways: the udev rule (50-ax_usb_nic.rules) pushes the
# device into vendor/proprietary mode, and the modprobe blacklist (ax_usb_nic_blacklist.conf)
# switches off the in-kernel ax88179_178a. Either can live in /etc or be baked into a
# kernel's boot image, so a kernel can be left with no usable driver by either file.
# Errors are collected from every section and reported once at the end.
ERRORS=()
ETC_VENDOR=0
[[ -e /etc/udev/rules.d/50-ax_usb_nic.rules ]] && ETC_VENDOR=1
ETC_BLACKLIST=0
[[ -e /etc/modprobe.d/ax_usb_nic_blacklist.conf ]] && ETC_BLACKLIST=1
HAVE_LSINITRAMFS=0
command -v lsinitramfs >/dev/null 2>&1 && HAVE_LSINITRAMFS=1
declare -A IMG_RULE IMG_BLACKLIST HAVE_IMG
if (( HAVE_LSINITRAMFS )); then
  for img in /boot/initrd.img-*; do
    [[ -e "$img" ]] || continue
    kver="$(basename "$img")"; kver="${kver#initrd.img-}"
    HAVE_IMG["$kver"]=1
    listing="$(lsinitramfs "$img" 2>/dev/null || true)"
    if grep -q '50-ax_usb_nic.rules' <<<"$listing"; then IMG_RULE["$kver"]=1; else IMG_RULE["$kver"]=0; fi
    if grep -q 'ax_usb_nic_blacklist.conf' <<<"$listing"; then IMG_BLACKLIST["$kver"]=1; else IMG_BLACKLIST["$kver"]=0; fi
  done
fi

yesno() { [[ "$1" == 1 ]] && echo yes || echo no; }

has_module_for() {
  [[ -n "$(find "/lib/modules/$1" -name 'ax_usb_nic.ko*' -print -quit 2>/dev/null)" ]]
}

# Shared rule used by both sections below, so they cannot drift apart.
# assess_kernel <kver> <img_known> sets ASSESS_KIND to ok | inkernel | notforced |
# error, plus ASSESS_MSG for error. img_known=1 means IMG_RULE/IMG_BLACKLIST hold
# this kernel's boot-image contents (lsinitramfs worked).
#
# The vendor rule always makes a missing module fatal: no driver would bind. The
# blacklist alone is fatal only when the kernel would actually boot with no driver,
# i.e. it is not the running kernel, or it is and nothing is bound to the adapter.
assess_kernel() {
  local kver="$1" img_known="$2"
  ASSESS_KIND="" ASSESS_MSG=""
  local img_rule=0 img_bl=0
  if (( img_known )); then
    img_rule="${IMG_RULE[$kver]:-0}"
    img_bl="${IMG_BLACKLIST[$kver]:-0}"
  fi
  local rule_forced=0 bl_forced=0
  (( ETC_VENDOR || img_rule )) && rule_forced=1
  (( ETC_BLACKLIST || img_bl )) && bl_forced=1

  if has_module_for "$kver"; then
    ASSESS_KIND=ok
    return 0
  fi
  if (( bl_forced )) && (( ! rule_forced )); then
    if [[ "$kver" == "$RUNNING_KERNEL" && -n "$BOUND_DRIVER" ]]; then
      ASSESS_KIND=inkernel
      return 0
    fi
  else
    if (( ! rule_forced && ! bl_forced )); then
      ASSESS_KIND=notforced
      return 0
    fi
  fi

  local why fix
  if (( rule_forced )); then
    why="vendor mode is forced by 50-ax_usb_nic.rules (/etc=$(yesno "$ETC_VENDOR"), image=$(yesno "$img_rule"))"
    fix="build the ax_usb_nic module for ${kver} or remove the vendor-mode rule and the blacklist"
  else
    why="ax88179_178a is blacklisted (/etc=$(yesno "$ETC_BLACKLIST"), image=$(yesno "$img_bl"))"
    fix="build the ax_usb_nic module for ${kver} or remove the blacklist"
  fi
  if (( img_known )) && [[ "$img_rule" != "$ETC_VENDOR" || "$img_bl" != "$ETC_BLACKLIST" ]]; then
    fix="the boot image and /etc disagree; rebuild it: sudo update-initramfs -u -k ${kver}"
  fi
  ASSESS_KIND=error
  ASSESS_MSG="ax_usb_nic module MISSING for ${kver} but ${why}; the adapter may boot with NO driver; fix: ${fix}"
}

declare -A ASSESSED_KERNELS=()

echo
echo "=== Per-kernel ax_usb_nic module check (bootable kernels) ==="
for vmlinuz in /boot/vmlinuz-*; do
  [[ -e "$vmlinuz" ]] || continue
  kver="${vmlinuz##*/vmlinuz-}"
  ASSESSED_KERNELS["$kver"]=1
  img_known="${HAVE_IMG[$kver]:-0}"
  assess_kernel "$kver" "$img_known"
  case "$ASSESS_KIND" in
    ok)
      echo "OK ${kver}"
      ;;
    inkernel)
      echo "MISSING ${kver}"
      echo "INFO ${kver}: ax88179_178a is switched off and there is no ax_usb_nic module, but ${BOUND_DRIVER} is bound (in-kernel)"
      ;;
    notforced)
      echo "MISSING ${kver}"
      echo "INFO ${kver}: no ax_usb_nic module; vendor mode is not forced, an in-kernel driver is used"
      ;;
    error)
      echo "MISSING ${kver}"
      ERRORS+=("$ASSESS_MSG")
      ;;
  esac
done

echo
echo "=== Boot images ==="
if (( ! HAVE_LSINITRAMFS )); then
  echo "lsinitramfs not available; skipping boot image checks"
else
  for img in /boot/initrd.img-*; do
    [[ -e "$img" ]] || continue
    kver="$(basename "$img")"; kver="${kver#initrd.img-}"
    rule="${IMG_RULE[$kver]:-0}"; bl="${IMG_BLACKLIST[$kver]:-0}"
    echo "kernel ${kver}: 50-ax_usb_nic.rules=$(yesno "$rule") ax_usb_nic_blacklist.conf=$(yesno "$bl")"
    # Same rule as the per-kernel section; kernels it already reported are not
    # duplicated here (the section above saw the image state too when available).
    if [[ -z "${ASSESSED_KERNELS[$kver]:-}" ]]; then
      assess_kernel "$kver" 1
      [[ "$ASSESS_KIND" == error ]] && ERRORS+=("$ASSESS_MSG")
    fi
    # image and /etc disagree about the vendor-mode rule or the blacklist
    if [[ "$rule" != "$ETC_VENDOR" ]]; then
      ERRORS+=("boot image for ${kver} and /etc disagree on the vendor-mode rule (image=$(yesno "$rule"), /etc=$(yesno "$ETC_VENDOR")); fix: sudo update-initramfs -u -k ${kver}")
    fi
    if [[ "$bl" != "$ETC_BLACKLIST" ]]; then
      ERRORS+=("boot image for ${kver} and /etc disagree on the modprobe blacklist (image=$(yesno "$bl"), /etc=$(yesno "$ETC_BLACKLIST")); fix: sudo update-initramfs -u -k ${kver}")
    fi
  done
fi

echo
if (( ${#ERRORS[@]} > 0 )); then
  for e in "${ERRORS[@]}"; do echo "ERROR: ${e}" >&2; done
  exit 1
fi
echo "verify.sh: all checks passed"
