#!/usr/bin/env bash
set -euo pipefail

# Build and install the official ASIX Linux driver (ax_usb_nic v4.1.0) via DKMS,
# applying our formally verified TX-timeout / NAPI / PAUSE flow-control patch.
#
# Usage:
#   sudo ./scripts/install-asix-dkms.sh
#   sudo ./scripts/install-asix-dkms.sh --uninstall

ASIX_REPO="https://github.com/ASIXElectronics/asix-usb-nic-linux-driver.git"
ASIX_COMMIT="42feb12"
PKG_NAME="ax-usb-nic"
PKG_VERSION="4.1.0-fix2"
SRC_DIR="/usr/src/${PKG_NAME}-${PKG_VERSION}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
PATCH_FILE="${REPO_ROOT}/patches/0001-asix-v4.1.0-fix-tx-timeout-napi-pause.patch"

# The boot image (initramfs) carries its own copy of the vendor-mode udev rule and
# the modprobe blacklist, so adding or removing them under /etc changes nothing at
# early boot until the images are rebuilt. Rebuild every kernel's image when the
# tool exists. On the success path a failure is fatal; on a removal path it is a
# loud warning that prints the exact command to run by hand.
rebuild_boot_images() {
  local severity="$1"   # "error" (install/success) or "warn" (removal)
  command -v update-initramfs >/dev/null 2>&1 || return 0
  if update-initramfs -u -k all; then
    return 0
  fi
  if [[ "$severity" == error ]]; then
    echo "ERROR: update-initramfs -u -k all failed; the boot images still hold the OLD vendor-mode files." >&2
    echo "       Rebuild by hand before rebooting: sudo update-initramfs -u -k all" >&2
    return 1
  fi
  echo "WARNING: update-initramfs -u -k all failed; the boot images still hold the OLD vendor-mode files." >&2
  echo "         Run by hand: sudo update-initramfs -u -k all" >&2
  return 0
}

# Build/verify only for kernels that can actually boot, i.e. one per existing
# /boot/vmlinuz-<version>. An orphan /lib/modules tree that nothing boots must not
# gate the vendor-mode switch on a module nobody will ever load.
bootable_kernels() {
  local v
  for v in /boot/vmlinuz-*; do
    [[ -e "$v" ]] || continue
    printf '%s\n' "${v##*/vmlinuz-}"
  done
}

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: run as root (sudo $0)" >&2
  exit 1
fi

if [[ "${1:-}" == "--uninstall" ]]; then
  echo "Removing ${PKG_NAME}/${PKG_VERSION} from DKMS..."
  dkms remove "${PKG_NAME}/${PKG_VERSION}" --all 2>/dev/null || true
  rm -rf "$SRC_DIR"
  rm -f /etc/modprobe.d/ax_usb_nic_blacklist.conf /etc/udev/rules.d/50-ax_usb_nic.rules
  depmod -a
  rebuild_boot_images warn
  echo "Uninstalled. Re-enable mainline driver with: modprobe ax88179_178a"
  exit 0
fi

for cmd in git dkms make gcc; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: missing required command '${cmd}'. Install build-essential, dkms, git, and linux-headers-$(uname -r)." >&2
    exit 1
  fi
done

# Install the distro's kernel headers meta package so headers follow every kernel
# upgrade. Without it, DKMS only builds for the single kernel installed at build
# time: on nespc an unattended 6.12.121 -> 6.12.122 upgrade left the new kernel with
# no ax_usb_nic module, and because the in-kernel driver is blacklisted and vendor
# mode is forced, that kernel booted with no network at all. Keep the per-kernel
# check below as well.
if command -v apt-get >/dev/null 2>&1; then
  distro_id="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | head -n1 | tr -d '"')"
  case "$distro_id" in
    debian) headers_meta="linux-headers-$(dpkg --print-architecture)" ;;
    ubuntu) headers_meta="linux-headers-generic" ;;
    *)      headers_meta="" ;;
  esac
  if [[ -n "$headers_meta" ]]; then
    echo "==> Ensuring kernel headers meta package (${headers_meta}) is installed..."
    apt-get install -y "$headers_meta" \
      || echo "WARNING: could not install ${headers_meta}; future kernels may not auto-build ax_usb_nic" >&2
  else
    echo "NOTE: no known headers meta package for distribution '${distro_id:-unknown}';" \
         "install one so future kernels auto-build ax_usb_nic" >&2
  fi
fi

if [[ ! -d "/lib/modules/$(uname -r)/build" ]]; then
  echo "ERROR: kernel headers missing at /lib/modules/$(uname -r)/build" >&2
  echo "Install with: apt-get install -y linux-headers-$(uname -r)" >&2
  exit 1
fi

if [[ ! -r "$PATCH_FILE" ]]; then
  echo "ERROR: patch file not found at ${PATCH_FILE}" >&2
  exit 1
fi

echo "==> Removing any prior ${PKG_NAME}/${PKG_VERSION} DKMS registration..."
dkms remove "${PKG_NAME}/${PKG_VERSION}" --all 2>/dev/null || true
rm -rf "$SRC_DIR"

echo "==> Cloning ASIX v4.1.0 (${ASIX_COMMIT}) into ${SRC_DIR}..."
git clone "$ASIX_REPO" "$SRC_DIR"
git -C "$SRC_DIR" checkout "$ASIX_COMMIT"

echo "==> Applying verified patch $(basename "$PATCH_FILE")..."
git -C "$SRC_DIR" apply "$PATCH_FILE"
rm -rf "${SRC_DIR}/.git"

echo "==> Writing ${SRC_DIR}/dkms.conf..."
cat > "${SRC_DIR}/dkms.conf" <<EOF
PACKAGE_NAME="${PKG_NAME}"
PACKAGE_VERSION="${PKG_VERSION}"
BUILT_MODULE_NAME[0]="ax_usb_nic"
DEST_MODULE_LOCATION[0]="/updates/dkms"
MAKE[0]="make -C \${kernel_source_dir} M=\${dkms_tree}/${PKG_NAME}/${PKG_VERSION}/build modules"
CLEAN="make -C \${kernel_source_dir} M=\${dkms_tree}/${PKG_NAME}/${PKG_VERSION}/build clean"
AUTOINSTALL="yes"
EOF

echo "==> Building and installing ax_usb_nic via DKMS..."
dkms add -m "$PKG_NAME" -v "$PKG_VERSION"
dkms build -m "$PKG_NAME" -v "$PKG_VERSION"
dkms install -m "$PKG_NAME" -v "$PKG_VERSION"

echo "==> Running dkms autoinstall for every bootable kernel that has headers..."
while IFS= read -r kver; do
  [[ -n "$kver" && -d "/lib/modules/${kver}/build" ]] || continue
  echo "    - autoinstall for ${kver}"
  dkms autoinstall -m "$PKG_NAME" -v "$PKG_VERSION" -k "$kver" >/dev/null 2>&1 \
    || dkms autoinstall -m "$PKG_NAME" -v "$PKG_VERSION" >/dev/null 2>&1 \
    || echo "WARNING: dkms autoinstall failed for ${kver}" >&2
done < <(bootable_kernels)

echo "==> Verifying ax_usb_nic is built for every bootable kernel:"
missing=()
while IFS= read -r kver; do
  [[ -n "$kver" ]] || continue
  if [[ -n "$(find "/lib/modules/${kver}" -name 'ax_usb_nic.ko*' -print -quit 2>/dev/null)" ]]; then
    echo "OK ${kver}"
  else
    echo "MISSING ${kver}"
    missing+=("$kver")
  fi
done < <(bootable_kernels)

# Refuse to force vendor mode / blacklist the in-kernel driver while any bootable
# kernel lacks ax_usb_nic: on such a kernel no driver would bind and the host would
# boot with no network at all (this is exactly what bricked nespc after the upgrade).
if (( ${#missing[@]} > 0 )); then
  echo "ERROR: ax_usb_nic is MISSING for bootable kernel(s): ${missing[*]}" >&2
  echo "Not installing the blacklist or the vendor-mode udev rule (removing any" >&2
  echo "left from a previous run); the in-kernel ax88179_178a stays usable." >&2
  rm -f /etc/modprobe.d/ax_usb_nic_blacklist.conf /etc/udev/rules.d/50-ax_usb_nic.rules
  depmod -a
  rebuild_boot_images warn
  exit 1
fi

echo "==> Installing clean LF ASIX blacklist, udev proprietary mode rule, and stability modprobe options..."
# Upstream ASIX v4.1.0 ships CRLF (\r\n) in ax_usb_nic_blacklist.conf and 50-ax_usb_nic.rules,
# which silently breaks modprobe blacklisting on Linux (parses "ax88179_178a\r").
cat > /etc/modprobe.d/ax_usb_nic_blacklist.conf <<'EOF'
blacklist ax88179_178a
install ax88179_178a /bin/false
EOF
chmod 0644 /etc/modprobe.d/ax_usb_nic_blacklist.conf
tr -d '\r' < "${SRC_DIR}/50-ax_usb_nic.rules" > /etc/udev/rules.d/50-ax_usb_nic.rules
chmod 0644 /etc/udev/rules.d/50-ax_usb_nic.rules
install -m 0644 "${REPO_ROOT}/modprobe/ax88179-stability.conf" /etc/modprobe.d/ax88179-stability.conf
depmod -a

# Rebuild the boot images so the vendor-mode rule + blacklist actually take effect
# at early boot (the initramfs carries its own copy). A failure here is fatal: the
# adapter would still come up in the old state on the next boot.
rebuild_boot_images error || exit 1

echo "==> Done! Boot images rebuilt; switch driver cleanly (or reboot):"
echo "    sudo modprobe -r ax88179_178a && sudo modprobe ax_usb_nic"
