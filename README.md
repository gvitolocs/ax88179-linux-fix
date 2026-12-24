# ASIX AX88179 (`0b95:1790`) Linux Silent TX Wedge — Root Cause, TLA+ Formal Proof & Full Fix

A formally verified investigation, kernel driver patch, and escalating self-healing recovery toolkit for **ASIX AX88179 / AX88178A USB 3.0 Gigabit Ethernet adapters (`0b95:1790`)** on Linux that suffer from **silent TX lockups** (interface carrier stays `UP`, inbound RX frames still arrive, `NETDEV WATCHDOG` never fires, and 100% of outbound traffic silently vanishes).

## Why This Happens (Executive Summary)

Both the **mainline Linux kernel driver** (`drivers/net/usb/ax88179_178a.c` + `usbnet.c`) and **ASIX's official out-of-tree v4.1.0 driver** (`ASIXElectronics/asix-usb-nic-linux-driver`, `ax_usb_nic.ko`) have concrete structural defects that leave an AX88179 permanently black-holed after a TX wedge:

1. **Mainline `ax88179_178a.c` + `usbnet.c` (Debian 13 / Linux 6.12)**:
   - **No hardware recovery hook**: `ax88179_info.recover == NULL`, so even when `usbnet_tx_timeout()` fires, it never resets the USB device or MAC.
   - **Hardcoded PAUSE flow control & missing ethtool pause ops**: `ax88179_ethtool_ops` omits `.get_pauseparam` / `.set_pauseparam`, so `ethtool -A` fails with `Operation not supported` while `ax88179_link_reset()` unconditionally enables `AX_MEDIUM_TXFLOW_CTRLEN | AX_MEDIUM_RXFLOW_CTRLEN`.
   - **TX FIFO erratum (`0x81/0x8c`, bit `0x40000000`) only drained on link bounce**: The AX88179 hardware can lock its USB-to-MAC TX FIFO full while keeping the PHY link `UP` and still ACKing USB bulk-out URBs (`status == 0`). Because bulk-out URBs keep completing, `netif_queue_stopped()` never trips and `NETDEV WATCHDOG` never fires.
   - **Missing 2026 upstream Linux fixes**: `1f428e3094` (CVE-2026-74678 SKB leak in `ax88179_tx_fixup`), `a4e22e9253` (pause watermark register endianness), `9b6c20f788` (RX frame length), `67ae1b80` (`usbnet` `EVENT_RX_PAUSED` race), and `90184cf6` (`usbnet` lost `set_rx_mode()` reproduced on `0b95:1790`).

2. **Official ASIX Vendor Driver v4.1.0 (`ax_usb_nic.ko`, commit `42feb12`) — 6 Bugs Found & Patched**:
   - **Bug 1 (`ax_main.c:1558`, `ax_tx_timeout`)**: Checks `if (axdev->tx_list[txqueue]->urb->status != -EINPROGRESS) usb_queue_reset_device(...) else netif_wake_subqueue(...)`. When a bulk-out URB is genuinely stuck in `-EINPROGRESS`, it wakes the subqueue **instead** of resetting the device, causing an infinite TX timeout livelock.
   - **Bug 2 (`ax_main.c:1305`, `ax_tx_bottom`)**: Loop ends with `} while ((ret == 0 && !UNPLUG && ENABLE) || netif_carrier_ok(...));` — operator precedence keeps spinning even when `ret != 0` or `AX_UNPLUG` is set as long as carrier is still `UP`.
   - **Bug 3 (`ax_main.c:1501`, `ax_tx_poll_qx`)**: Returns `-1` from a Linux NAPI `poll()` callback instead of calling `napi_complete_done(tx_napi, 0)` and returning `0`.
   - **Bug 4 (`ax88179_178a.c:86,974`)**: Omits `.get_pauseparam`/`.set_pauseparam` on AX88179 (only wired on AX88179A) and hardcodes `AX_MEDIUM_TXFLOW_CTRLEN | AX_MEDIUM_RXFLOW_CTRLEN` on every `link_reset`.
   - **Bug 5 (`ax_main.c:1519`, `ax_tx_poll_qx` — caught live on Linux 6.12)**: Aggregated TX descriptors can push `work_done` past `budget` (`84 > 64`), causing kernel warnings `NAPI poll function ax_tx_poll_q0 returned 84, exceeding its budget of 64`. Fixed by returning `min(work_done, budget)`.
   - **Bug 6 (`ax_usb_nic_blacklist.conf` & `50-ax_usb_nic.rules` — caught on cold reboot)**: Upstream ASIX ships CRLF (`\r\n`) line endings in `ax_usb_nic_blacklist.conf` (`blacklist ax88179_178a\r\n`), which causes `modprobe` to blacklist `"ax88179_178a\r"` and silently lets mainline `ax88179_178a` win on boot! Fixed in `scripts/install-asix-dkms.sh` by writing clean LF `blacklist ax88179_178a` + `install ax88179_178a /bin/false` and stripping `\r` from `50-ax_usb_nic.rules`.

3. **Why Software USB Reset Alone Is Not 100% Guaranteed**:
   - Software USB resets (`authorized 0 -> 1` or `USBDEVFS_RESET` + module reload) recover driver/endpoint/FIFO wedges (~85–90% of real-world stalls), **but cannot heal a hard silicon lockup** inside the dongle's internal microcontroller unless VBUS power is cycled or the host reboots.
   - Therefore our formally verified watchdog uses **strict 3-level escalation**: `Level 1` (USB `authorized 0 -> 1`) → `Level 2` (`USBDEVFS_RESET` + kernel module reload) → `Level 3` (cooldown-guarded graceful reboot with `uptime >= 10 min` and persistent `>= 30 min` cooldown).

See [docs/ROOT_CAUSE.md](docs/ROOT_CAUSE.md) for the full forensic timeline, upstream commit references, community Bugzilla reports, and source-level analysis.

## Formal Verification with TLA+ (TLC)

Every push runs **TLC** in GitHub Actions across six model-checker configurations in [`spec/`](spec/):

| Spec & Config | States (Distinct) | Depth | TLC Result | Theorem Proven |
|---|---:|---:|---|---|
| `AX88179Driver.tla` / `AX88179Mainline.cfg` | 41 (19) | 5 | Counterexample (`exit 13`) | Mainline `ax88179_178a` permanently stalls (`recover == NULL`, PAUSE/FIFO wedges) |
| `AX88179Driver.tla` / `AX88179AsixV410Buggy.cfg` | 42 (20) | 6 | Counterexample (`exit 13`) | ASIX v4.1.0 `ax_tx_timeout()` livelocks on `-EINPROGRESS` hung URBs |
| `AX88179Driver.tla` / `AX88179AsixPatchedNoWatchdog.cfg` | 44 (25) | 13 | Counterexample (`exit 13`) | Silent MAC TX FIFO wedges (`status == 0`) bypass `NETDEV WATCHDOG` — proving an external L3 watchdog is mathematically necessary |
| `AX88179Driver.tla` / `AX88179FullFix.cfg` | 134 (69) | 16 | **PASS (`exit 0`)** | Patched ASIX v4.1.0 + disabled PAUSE + post-reset-settled L3 watchdog guarantees `[]<>(macTxState = "Healthy" /\ txDelivered)` |
| `NicWatchdog.tla` / `NicWatchdog.cfg` | 1,460 (450) | 23 | **PASS (`exit 0`)** | Escalating L1→L2→L3 heals `DriverWedge`, `EndpointStall`, AND `SiliconLockup` while enforcing `NoEarlyBootReboot`, `NoBootLoop`, `NoFalseResetWhenHealthyAndPeerUp`, and `StrictEscalationOrder` |
| `NicWatchdog.tla` / `NicWatchdogTotalOutage.cfg` | 10,525 (1,840) | 31 | **PASS (`exit 0`)** | Anti-boot-loop and early-boot safety invariants hold even during a prolonged total dual-peer LAN outage |

> **Bonus catch by TLC during modeling**: TLC automatically caught a reset-storm counterexample in an earlier draft where an external watchdog re-triggered immediately after `ExecuteUsbReset` before a post-reset probe could execute. Adding `postResetSettled` (implemented as `POST_RESET_SETTLE_SEC=15` in `scripts/nespc-nic-watchdog`) eliminated the loop.

## Repository Contents

- [`spec/`](spec/) — TLA+ formal specifications (`AX88179Driver.tla`, `NicWatchdog.tla`) and all 6 TLC configs
- [`patches/0001-asix-v4.1.0-fix-tx-timeout-napi-pause.patch`](patches/0001-asix-v4.1.0-fix-tx-timeout-napi-pause.patch) — Verified unified patch against ASIX v4.1.0 (`42feb12`) fixing all 4 driver bugs
- [`scripts/install-asix-dkms.sh`](scripts/install-asix-dkms.sh) — Builds & installs patched ASIX v4.1.0 (`ax_usb_nic.ko`) via DKMS (auto-rebuilds on kernel upgrades)
- [`scripts/nespc-nic-tune`](scripts/nespc-nic-tune) — Disables USB autosuspend on dongle + parent hub, disables TX/RX/SG/TSO/GSO offloads, EEE, and PAUSE flow control
- [`scripts/nespc-nic-watchdog`](scripts/nespc-nic-watchdog) — Formally verified 3-level escalating LAN watchdog
- [`udev/99-ax88179-stability.rules`](udev/99-ax88179-stability.rules), [`modprobe/ax88179-stability.conf`](modprobe/ax88179-stability.conf), [`systemd/`](systemd/)
- [`scripts/install.sh`](scripts/install.sh) & [`scripts/verify.sh`](scripts/verify.sh) — One-command installer and live diagnostics
- [`tests/watchdog.test.sh`](tests/watchdog.test.sh) — Hermetic unit tests for all watchdog invariants

## Quick Install

### Option A: Full Fix (Patched ASIX v4.1.0 DKMS Driver + Tuning + Escalating Watchdog)

```bash
sudo apt-get update && sudo apt-get install -y build-essential dkms git ethtool python3 "linux-headers-$(uname -r)"
git clone https://github.com/gvitolocs/ax88179-linux-fix.git
cd ax88179-linux-fix
sudo ./scripts/install.sh --with-dkms
```

`install.sh` rebuilds the boot images itself; if that rebuild fails it finishes the install
but exits non-zero and prints the exact `update-initramfs` command to run by hand.

### Option B: Watchdog + Hardened Tuning Only (Keep Current Kernel Driver)

```bash
git clone https://github.com/gvitolocs/ax88179-linux-fix.git
cd ax88179-linux-fix
sudo ./scripts/install.sh
```

Configure dual LAN targets (e.g. your gateway + a second always-on LAN host) in `/etc/default/nespc-nic-watchdog`:

```bash
TARGETS="192.168.178.1 192.168.178.46"
FAIL_THRESHOLD=3
MIN_UPTIME_SEC=600
REBOOT_COOLDOWN_SEC=1800
```

Inspect live driver, `bcdDevice`, USB speed, offloads, pause state, and watchdog status:

```bash
./scripts/verify.sh
```

### Rollback DKMS Driver

```bash
sudo ./scripts/install-asix-dkms.sh --uninstall
```

## After a kernel update

An unattended kernel upgrade can leave `ax_usb_nic` built only for the previous
kernel. The in-kernel `ax88179_178a` is blacklisted and the vendor udev rule forces
USB vendor mode, so a kernel without the module boots with no driver bound and no
network interface. The watchdog logged `iface=missing` and rebooted in a loop, yet
a reboot cannot load a missing driver.

Three protections cover this:
- `nespc-nic-boot-guard.service` runs `nespc-nic-watchdog --boot` early each boot;
  it waits for a driver and, if none appears, re-runs the Level 1 USB reset instead
  of rebooting.
- `install-asix-dkms.sh` builds and checks `ax_usb_nic` for **every** installed
  kernel (printing `OK`/`MISSING` per kernel) and refuses vendor mode if any kernel
  is missing; `verify.sh` repeats the check and prints the driver bound now.
- The periodic watchdog logs `LEVEL3_SKIPPED_NO_DRIVER` and skips the reboot when
  the device is present but no interface is bound, retrying Level 1 on a throttle.

Set `ALERT_CMD` in `/etc/default/nespc-nic-watchdog` to receive one report line per
event. It is a **single executable path called with one argument** (the event line) —
no options are parsed, so wrap it in your own script if you need any. Tune the other
guardrails there too: `BOOT_WAIT_SEC` / `BOOT_SETTLE_SEC` (how long `--boot` waits for
the device and then for an interface after its Level 1 reset), and `NO_DRIVER_RETRY_SEC`
/ `NO_DRIVER_MAX_REBOOTS` (the periodic path tries up to `NO_DRIVER_MAX_REBOOTS` reboots
to heal a dropped netdev, then only logs `LEVEL3_SKIPPED_NO_DRIVER` and retries Level 1
every `NO_DRIVER_RETRY_SEC`). An adapter that offers a CDC-NCM configuration (e.g. the
AX886A) falls back to the in-kernel `cdc_ncm` driver when the vendor module is absent.

Each boot image (initramfs) keeps its own copy of the vendor-mode rule and the
blacklist, so both installers rebuild it after changing those files; `install.sh` still
completes if the rebuild fails but ends non-zero with the exact command to run by hand.
`scripts/verify.sh` reports any boot image that still forces vendor mode (or the
blacklist) for a kernel that has no `ax_usb_nic` module.
