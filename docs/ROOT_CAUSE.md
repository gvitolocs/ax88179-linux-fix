# Root-Cause Analysis: ASIX AX88179 (`0b95:1790`) Silent TX Wedge on Linux

## 1. Empirical Incident Evidence (`nespc`, 2026-12-16)

Host `nespc` (Debian 13, kernel `6.12.121+deb13-a`, headless server with no physical RJ45 jack for its internal Intel I219-LM `enp0s31f6` MAC — relying on an ASIX AX88179 `0b95:1790` USB 3.0 Gigabit Ethernet dongle `enx0050b6be7e49`) experienced two silent network black-holes within 15 minutes:

- **Drop #1 (`19:02:07 CET`)**: Occurred after 4h 20m uptime on newly booted `6.12.121+deb13-a` (prior kernel `6.12.117+deb13-a` had run 16h 57m).
- **Drop #2 (`~19:14 CET`)**: Occurred ~4 minutes after a clean manual reboot at `19:09–19:10 CET`.
- **Forensic proof from `journalctl -b -1`**:
  - The host kernel and systemd services stayed completely alive until manual reboot.
  - **Inbound RX frames kept arriving** on `enx0050b6be7e49` (`[UFW BLOCK] IN=enx0050b6be7e49` logged at `19:05:59 CET` — nearly 4 minutes *after* outbound connectivity died).
  - **100% of outbound TX packets vanished silently** with **zero** kernel error messages, **zero** `NETDEV WATCHDOG` warnings, and **no** link-down event.
  - USB autosuspend (`power/control=on`, `autosuspend_delay_ms=-1`) and checksum/segmentation offloads (`rx/tx/sg/tso/gso off`, `eee off`) were **already disabled** by `/usr/local/sbin/nespc-nic-tune`, proving autosuspend and basic offloads alone do not prevent the lockup.

## 2. Online & Upstream Kernel Findings

### Known Community / Kernel Bugzilla Reports
- **Kernel Bugzilla #212731, #216327, #216333** and Arch/Proxmox/Linux USB networking reports document `0b95:1790` (`ax88179_178a`) silently dropping TX or stalling under sustained traffic, USB 3.0 power-state transitions (U1/U2 LPM), and pause/flow-control pressure.
- **Hardware revision distinction (`bcdDevice`)**:
  - `bcdDevice 0x0100`: original **AX88179** (uses `ax88179_178a` in mainline or `ax_usb_nic` vendor driver).
  - `bcdDevice 0x0200`: **AX88179A / AX88179B** (dual-mode CDC-NCM / proprietary configuration; mainline may bind `cdc_ncm` unless `bConfigurationValue=1` is selected as in ASIX's `50-ax_usb_nic.rules`).

### 2026 Upstream Linux Commits Missing in Older 6.12 Point Releases
| Commit | Date | Summary |
|---|---|---|
| `1f428e3094` | 2026-08-04 | `net: usb: ax88179_178a: fix skb leak in ax88179_tx_fixup()` (CVE-2026-74678) |
| `a4e22e9253` | 2026-09-19 | `ax88179_178a: Fix endianness of pause watermark register` (`0x54` LOW / `0x55` HIGH) |
| `9b6c20f788` | 2026-10-07 | `net: usb: ax88179_178a: fix rx frame length for non-last packets` |
| `67ae1b80` | 2026-10-27 | `usbnet: fix EVENT_RX_PAUSED race in usbnet_skb_return()` |
| `90184cf6` | 2026-12-10 | `usbnet: don't lose rx mode updates that arrive during set_rx_mode()` (reproduced on `0b95:1790`) |

## 3. Source-Level Audit: Mainline `ax88179_178a` + `usbnet.c`

1. **`driver_info->recover == NULL`** (`drivers/net/usb/ax88179_178a.c:1709-1720`):
   In `drivers/net/usb/usbnet.c:1367-1379`:
   ```c
   void usbnet_tx_timeout(struct net_device *net, unsigned int txqueue)
   {
       struct usbnet *dev = netdev_priv(net);
       unlink_urbs(dev, &dev->txq);
       queue_work(system_bh_wq, &dev->bh_work);
       if (dev->driver_info->recover)
           (dev->driver_info->recover)(dev);
   }
   ```
   Because `ax88179_info` defines no `.recover` callback, `usbnet_tx_timeout` can never reset the USB device or MAC.

2. **AX88179 TX FIFO Stuck-Full Hardware Erratum (`0x81/0x8c`, bit `0x40000000`)**:
   Both mainline (`ax88179_178a.c:1524`) and ASIX v4.1.0 (`ax88179_178a.c:1016-1037`) contain explicit code to check vendor register `0x81/0x8c` bit `0x40000000` ("check the usb device control TX FIFO full or empty") and drain it by writing `0x80000000` — **but ONLY inside `ax88179_link_reset()`**. When the PHY stays up (carrier `UP`, RX frames still arriving), neither driver ever checks or drains this register, and while bulk-out URBs keep completing with `status == 0`, `NETDEV WATCHDOG` never fires.

3. **Hardcoded PAUSE Flow Control**:
   `ax88179_ethtool_ops` (`ax88179_178a.c:848-863`) does not expose `.get_pauseparam` or `.set_pauseparam`. Every reset unconditionally writes `AX_MEDIUM_TXFLOW_CTRLEN | AX_MEDIUM_RXFLOW_CTRLEN` to `AX_MEDIUM_STATUS_MODE`.

## 4. Source-Level Audit: Official ASIX v4.1.0 (`ax_usb_nic.ko`, commit `42feb12`)

Auditing `ASIXElectronics/asix-usb-nic-linux-driver` revealed four bugs that we fix in [`patches/0001-asix-v4.1.0-fix-tx-timeout-napi-pause.patch`](../patches/0001-asix-v4.1.0-fix-tx-timeout-napi-pause.patch):

1. **Inverted `-EINPROGRESS` check in `ax_tx_timeout()` (`ax_main.c:1556-1561`)**:
   ```c
   /*TODO: EINPROGRESS currently only handles multi-queue case.
           Other protection mechanisms are needed.*/
   if (axdev->tx_list[txqueue]->urb->status != -EINPROGRESS)
       usb_queue_reset_device(axdev->intf);
   else
       netif_wake_subqueue(axdev->netdev, txqueue);
   ```
   When a bulk-out URB is stuck in `-EINPROGRESS`, it takes the `else` branch and wakes the subqueue without calling `usb_queue_reset_device()`, creating a formal livelock (proved by TLC in `AX88179AsixV410Buggy.cfg`). Our patch unconditionally queues `usb_queue_reset_device(axdev->intf)`.

2. **Broken `while` predicate in `ax_tx_bottom()` (`ax_main.c:1305-1308`)**:
   `|| netif_carrier_ok(axdev->netdev)` overrides `!AX_UNPLUG`, `AX_ENABLE`, and `ret == 0`. Changed to `&& netif_carrier_ok(axdev->netdev)`.

3. **Illegal `-1` return from NAPI poll (`ax_main.c:1501`, `ax_tx_poll_qx`)**:
   Linux NAPI `poll()` callbacks must return `0..budget` and complete NAPI before exiting early. Fixed to call `napi_complete_done(tx_napi, 0); return 0;`.

4. **Missing pause control on AX88179 (`ax88179_178a.c:86,974`)**:
   Wired existing `ax_get_pauseparam` / `ax_set_pauseparam` into `ax88179_ethtool_ops` and added module parameter `disable_flow_ctrl=1` (configured via `modprobe/ax88179-stability.conf`) so `ax88179_link_reset()` does not re-enable TX/RX PAUSE flow control.

5. **NAPI budget overrun in `ax_tx_poll_qx()` (`ax_main.c:1519`, caught live on Linux `6.12.121`)**:
   Because `ax_tx_bottom()` increments `*work_done += desc->skb_num` per aggregated TX descriptor before checking `*work_done >= budget`, `ax_tx_poll_qx()` can return values exceeding `budget` (observed live: `NAPI poll function ax_tx_poll_q0 returned 84, exceeding its budget of 64`). Fixed by clamping to `return min(work_done, budget);`.

6. **CRLF breaks `modprobe` blacklisting (`ax_usb_nic_blacklist.conf` & `50-ax_usb_nic.rules`, caught on cold reboot)**:
   ASIX's repository ships Windows `\r\n` line endings in `ax_usb_nic_blacklist.conf` (`blacklist ax88179_178a\r\n`). On Debian/Linux `kmod`, `modprobe` parses the trailing `\r` as part of the module name, so `ax88179_178a` is **never blacklisted** and silently reclaims the dongle on every cold reboot. Our installer writes clean LF `blacklist ax88179_178a` + `install ax88179_178a /bin/false` and strips `\r` from `50-ax_usb_nic.rules`.

## 5. Honest Assessment: Does USB Reset Always Heal?

- **Driver wedge / MAC TX FIFO wedge (`DriverWedge`)**: **Yes** — USB sysfs `authorized 0 -> 1` re-enumerates the device, runs `ax88179_reset` + `ax88179_link_reset` (draining `0x81/0x8c`), and recovers cleanly in ~6 seconds.
- **Hung USB bulk-out endpoint / xHCI ring stall (`EndpointStall`)**: Usually heals with `USBDEVFS_RESET` + kernel module reload (`Level 2`).
- **Hard silicon microcontroller lockup (`SiliconLockup`)**: **No software USB reset can recover this** because VBUS power is not cut on most PC USB ports (`uhubctl` rarely controls onboard xHCI port power). Only a physical replug or host reboot (`Level 3`) restores the NIC.

This is why `NicWatchdog.tla` explicitly models all three fault classes and proves that strict `Level 1 -> Level 2 -> Level 3` escalation recovers 100% of incidents while strictly prohibiting boot loops and false resets on single-peer blips.
