---------------------------- MODULE AX88179Driver ----------------------------
(***************************************************************************)
(* Formal TLA+ model of the ASIX AX88179 (0b95:1790) USB 3.0 Gigabit       *)
(* Ethernet TX/recovery state machine across three driver variants:        *)
(*                                                                         *)
(*  1. "mainline_usbnet" : Linux drivers/net/usb/ax88179_178a.c + usbnet.c *)
(*     - ax88179_info.recover == NULL (usbnet_tx_timeout never resets)     *)
(*     - TX/RX PAUSE flow control hardcoded on (no set_pauseparam)         *)
(*     - MAC TX FIFO erratum (0x81/0x8c bit 0x40000000) only drained on    *)
(*       link_reset, never when PHY carrier stays UP                       *)
(*                                                                         *)
(*  2. "asix_v4_1_0"     : ASIXElectronics/asix-usb-nic-linux-driver 4.1.0 *)
(*     - ax_main.c:1558 ax_tx_timeout() skips usb_queue_reset_device()     *)
(*       when tx_list[q]->urb->status == -EINPROGRESS and wakes subqueue   *)
(*     - Still has no silent TX FIFO detector while carrier stays UP       *)
(*                                                                         *)
(*  3. "asix_patched"    : Patched ASIX v4.1.0 (this repository)           *)
(*     - Fixes ax_tx_timeout() to call usb_queue_reset_device() on hung    *)
(*       -EINPROGRESS URBs across all TX descriptors                       *)
(*     - Fixes ax_tx_bottom() loop termination and ax_tx_poll_qx() NAPI    *)
(*     - Disables hardcoded TX/RX PAUSE flow control on link_reset         *)
(*     - Paired with external L3 TX-liveness watchdog for silent silicon   *)
(*       TX FIFO wedges where USB bulk-out keeps ACKing status == 0        *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    DRIVER_MODE,              \* "mainline_usbnet" | "asix_v4_1_0" | "asix_patched"
    ENABLE_EXTERNAL_WATCHDOG, \* TRUE | FALSE
    TX_FLOW_CTRL,             \* TRUE | FALSE (AX_MEDIUM_TXFLOW_CTRLEN)
    TX_QLEN,                  \* Max software TX queue depth (e.g., 2)
    MAX_FAULTS                \* Bounded fault injections for finite liveness checking

ASSUME DRIVER_MODE \in {"mainline_usbnet", "asix_v4_1_0", "asix_patched"}
ASSUME ENABLE_EXTERNAL_WATCHDOG \in BOOLEAN
ASSUME TX_FLOW_CTRL \in BOOLEAN
ASSUME TX_QLEN \in Nat /\ TX_QLEN >= 1
ASSUME MAX_FAULTS \in Nat

VARIABLES
    carrier,         \* "UP" | "DOWN"
    rxAlive,         \* BOOLEAN (inbound frames still arrive during silent TX wedge)
    macTxState,      \* "Healthy" | "PauseStuck" | "FifoWedged" | "UrbHung"
    txQueue,         \* 0..TX_QLEN (queued skbs waiting for TX)
    queueStopped,    \* BOOLEAN (netif_queue_stopped)
    urbStatus,       \* "Idle" | "InProgress" | "Done"
    txTimeoutFired,  \* BOOLEAN (kernel NETDEV WATCHDOG fired)
    usbResetPending, \* BOOLEAN (usb_queue_reset_device / USB reset queued)
    txDelivered,     \* BOOLEAN (at least one outbound packet hit the wire since last fault)
    postResetSettled,\* BOOLEAN (watchdog must wait for a post-reset probe before re-triggering)
    faultsInjected   \* 0..MAX_FAULTS

vars == <<carrier, rxAlive, macTxState, txQueue, queueStopped,
          urbStatus, txTimeoutFired, usbResetPending, txDelivered,
          postResetSettled, faultsInjected>>

TypeOK ==
    /\ carrier \in {"UP", "DOWN"}
    /\ rxAlive \in BOOLEAN
    /\ macTxState \in {"Healthy", "PauseStuck", "FifoWedged", "UrbHung"}
    /\ txQueue \in 0..TX_QLEN
    /\ queueStopped \in BOOLEAN
    /\ urbStatus \in {"Idle", "InProgress", "Done"}
    /\ txTimeoutFired \in BOOLEAN
    /\ usbResetPending \in BOOLEAN
    /\ txDelivered \in BOOLEAN
    /\ postResetSettled \in BOOLEAN
    /\ faultsInjected \in 0..MAX_FAULTS

Init ==
    /\ carrier = "UP"
    /\ rxAlive = TRUE
    /\ macTxState = "Healthy"
    /\ txQueue = 0
    /\ queueStopped = FALSE
    /\ urbStatus = "Idle"
    /\ txTimeoutFired = FALSE
    /\ usbResetPending = FALSE
    /\ txDelivered = TRUE
    /\ postResetSettled = TRUE
    /\ faultsInjected = 0

(***************************************************************************)
(* Fault Injection: Hardware/Protocol Failure Modes                        *)
(* Notice that in ALL three fault modes, carrier remains "UP" and rxAlive  *)
(* remains TRUE — matching nespc's empirical 2026-12-16 logs where inbound *)
(* UFW packets arrived at 19:05:59 CET while 100% of outbound TX vanished. *)
(***************************************************************************)
InjectPauseWedge ==
    /\ TX_FLOW_CTRL = TRUE
    /\ macTxState = "Healthy"
    /\ faultsInjected < MAX_FAULTS
    /\ macTxState' = "PauseStuck"
    /\ txDelivered' = FALSE
    /\ faultsInjected' = faultsInjected + 1
    /\ UNCHANGED <<carrier, rxAlive, txQueue, queueStopped,
                   urbStatus, txTimeoutFired, usbResetPending, postResetSettled>>

InjectSilentFifoWedge ==
    \* AX88179 MAC TX FIFO stuck full (reg 0x81/0x8c bit 0x40000000) while
    \* USB transceiver still ACKs bulk-out URBs with status == 0.
    /\ macTxState = "Healthy"
    /\ faultsInjected < MAX_FAULTS
    /\ macTxState' = "FifoWedged"
    /\ txDelivered' = FALSE
    /\ faultsInjected' = faultsInjected + 1
    /\ UNCHANGED <<carrier, rxAlive, txQueue, queueStopped,
                   urbStatus, txTimeoutFired, usbResetPending, postResetSettled>>

InjectHungBulkOutUrb ==
    \* USB bulk-out endpoint stalls leaving URB stuck in -EINPROGRESS.
    /\ macTxState = "Healthy"
    /\ faultsInjected < MAX_FAULTS
    /\ macTxState' = "UrbHung"
    /\ urbStatus' = "InProgress"
    /\ txDelivered' = FALSE
    /\ faultsInjected' = faultsInjected + 1
    /\ UNCHANGED <<carrier, rxAlive, txQueue, queueStopped,
                   txTimeoutFired, usbResetPending, postResetSettled>>

(***************************************************************************)
(* Host Stack Transmit Path (ndo_start_xmit)                               *)
(***************************************************************************)
HostTransmit ==
    /\ carrier = "UP"
    /\ ~queueStopped
    /\ ~usbResetPending
    /\ IF txQueue < TX_QLEN THEN
           /\ txQueue' = txQueue + 1
           /\ queueStopped' = (txQueue + 1 >= TX_QLEN)
       ELSE
           /\ txQueue' = txQueue
           /\ queueStopped' = TRUE
    /\ UNCHANGED <<carrier, rxAlive, macTxState, urbStatus,
                   txTimeoutFired, usbResetPending, txDelivered,
                   postResetSettled, faultsInjected>>

(***************************************************************************)
(* Driver Submits Bulk-Out URB                                             *)
(***************************************************************************)
DriverSubmitUrb ==
    /\ ~usbResetPending
    /\ txQueue > 0
    /\ urbStatus = "Idle"
    /\ urbStatus' = "InProgress"
    /\ UNCHANGED <<carrier, rxAlive, macTxState, txQueue, queueStopped,
                   txTimeoutFired, usbResetPending, txDelivered,
                   postResetSettled, faultsInjected>>

(***************************************************************************)
(* USB Bulk-Out URB Completion Callback (tx_complete / ax_write_bulk_cb)   *)
(* - In "Healthy": URB completes, frame hits the wire (txDelivered = TRUE) *)
(* - In "FifoWedged" or "PauseStuck": USB transceiver STILL ACKs status=0  *)
(*   while the wedged MAC drops/holds the frame -> queue drains,           *)
(*   queueStopped clears, NETDEV WATCHDOG NEVER FIRES!                     *)
(* - In "UrbHung": URB NEVER completes (stays "InProgress" = -EINPROGRESS) *)
(***************************************************************************)
UsbBulkOutComplete ==
    /\ ~usbResetPending
    /\ urbStatus = "InProgress"
    /\ macTxState \in {"Healthy", "PauseStuck", "FifoWedged"}
    /\ urbStatus' = "Idle"
    /\ txQueue' = IF txQueue > 0 THEN txQueue - 1 ELSE 0
    /\ queueStopped' = FALSE
    /\ txDelivered' = IF macTxState = "Healthy" THEN TRUE ELSE txDelivered
    /\ postResetSettled' = TRUE
    /\ UNCHANGED <<carrier, rxAlive, macTxState, txTimeoutFired,
                   usbResetPending, faultsInjected>>

(***************************************************************************)
(* Kernel NETDEV WATCHDOG (fires ONLY if queueStopped = TRUE AND the       *)
(* in-flight URB fails to complete within dev->watchdog_timeo = 5s, i.e.,  *)
(* urbStatus = "InProgress" and the bulk-out pipe is stalled in "UrbHung") *)
(***************************************************************************)
KernelNetdevWatchdog ==
    /\ carrier = "UP"
    /\ queueStopped = TRUE
    /\ urbStatus = "InProgress"
    /\ macTxState = "UrbHung"
    /\ ~txTimeoutFired
    /\ ~usbResetPending
    /\ txTimeoutFired' = TRUE
    /\ postResetSettled' = TRUE
    /\ UNCHANGED <<carrier, rxAlive, macTxState, txQueue, queueStopped,
                   urbStatus, usbResetPending, txDelivered, faultsInjected>>

(***************************************************************************)
(* Driver ndo_tx_timeout Handler                                           *)
(*  - mainline_usbnet: usbnet_tx_timeout() unlinks URBs & wakes bh_work,   *)
(*    but ax88179_info.recover == NULL -> NEVER resets USB device/MAC!     *)
(*  - asix_v4_1_0: ax_main.c:1558 checks (urb->status != -EINPROGRESS)     *)
(*    to reset; when urbStatus = "InProgress" (-EINPROGRESS), it calls     *)
(*    netif_wake_subqueue() instead of usb_queue_reset_device()!           *)
(*  - asix_patched: ALWAYS calls usb_queue_reset_device() on tx_timeout!   *)
(***************************************************************************)
DriverHandleTxTimeout ==
    /\ txTimeoutFired = TRUE
    /\ ~usbResetPending
    /\ txTimeoutFired' = FALSE
    /\ IF DRIVER_MODE = "mainline_usbnet" THEN
           \* Unlinks hung URB and reopens queue, but driver_info->recover == NULL
           \* so underlying macTxState remains broken!
           /\ txQueue' = 0
           /\ queueStopped' = FALSE
           /\ usbResetPending' = FALSE
           /\ urbStatus' = IF macTxState = "UrbHung" THEN "InProgress" ELSE "Idle"
       ELSE IF DRIVER_MODE = "asix_v4_1_0" THEN
           IF urbStatus /= "InProgress" THEN
               /\ usbResetPending' = TRUE
               /\ UNCHANGED <<txQueue, queueStopped, urbStatus>>
           ELSE
               \* BUG (ax_main.c:1558): wakes subqueue instead of resetting!
               /\ queueStopped' = FALSE
               /\ usbResetPending' = FALSE
               /\ UNCHANGED <<txQueue, urbStatus>>
       ELSE
           \* DRIVER_MODE = "asix_patched": unconditionally queues USB reset
           /\ usbResetPending' = TRUE
           /\ UNCHANGED <<txQueue, queueStopped, urbStatus>>
    /\ UNCHANGED <<carrier, rxAlive, macTxState, txDelivered,
                   postResetSettled, faultsInjected>>

(***************************************************************************)
(* External L3 TX-Liveness Watchdog (nespc-nic-watchdog)                   *)
(* Detects that outbound LAN probes fail (~txDelivered) even when carrier  *)
(* is UP and RX frames still arrive, and triggers USB reset / recovery.    *)
(* Requires postResetSettled = TRUE so a fresh reset gets a settle/probe   *)
(* window before the watchdog can fire again (prevents reset-storm!).      *)
(***************************************************************************)
ExternalWatchdogTrigger ==
    /\ ENABLE_EXTERNAL_WATCHDOG = TRUE
    /\ carrier = "UP"
    /\ ~txDelivered
    /\ postResetSettled = TRUE
    /\ ~usbResetPending
    /\ usbResetPending' = TRUE
    /\ UNCHANGED <<carrier, rxAlive, macTxState, txQueue, queueStopped,
                   urbStatus, txTimeoutFired, txDelivered,
                   postResetSettled, faultsInjected>>

(***************************************************************************)
(* USB Device Reset Execution (usb_queue_reset_device / authorized 0->1)   *)
(* Re-initializes the AX88179 MAC, drains 0x81/0x8c TX FIFO, clears URBs.  *)
(***************************************************************************)
ExecuteUsbReset ==
    /\ usbResetPending = TRUE
    /\ macTxState' = "Healthy"
    /\ txQueue' = 0
    /\ queueStopped' = FALSE
    /\ urbStatus' = "Idle"
    /\ txTimeoutFired' = FALSE
    /\ usbResetPending' = FALSE
    /\ postResetSettled' = FALSE
    /\ UNCHANGED <<carrier, rxAlive, txDelivered, faultsInjected>>

Next ==
    \/ InjectPauseWedge
    \/ InjectSilentFifoWedge
    \/ InjectHungBulkOutUrb
    \/ HostTransmit
    \/ DriverSubmitUrb
    \/ UsbBulkOutComplete
    \/ KernelNetdevWatchdog
    \/ DriverHandleTxTimeout
    \/ ExternalWatchdogTrigger
    \/ ExecuteUsbReset

(***************************************************************************)
(* Fairness: Host keeps sending traffic, USB stack processes URBs/timers,  *)
(* and recovery paths make progress whenever enabled. Faults are NOT fair  *)
(* (hardware is never forced to break, only allowed to break).             *)
(***************************************************************************)
Fairness ==
    /\ WF_vars(HostTransmit)
    /\ WF_vars(DriverSubmitUrb)
    /\ WF_vars(UsbBulkOutComplete)
    /\ WF_vars(KernelNetdevWatchdog)
    /\ WF_vars(DriverHandleTxTimeout)
    /\ WF_vars(ExternalWatchdogTrigger)
    /\ WF_vars(ExecuteUsbReset)

Spec == Init /\ [][Next]_vars /\ Fairness

(***************************************************************************)
(* Safety & Liveness Properties                                            *)
(***************************************************************************)
NoPauseWedge ==
    TX_FLOW_CTRL = FALSE => macTxState /= "PauseStuck"

ResetOnlyWhenUnhealthy ==
    usbResetPending => (macTxState /= "Healthy" \/ ~txDelivered)

\* Core Liveness: Regardless of which TX wedge occurs, the NIC MUST
\* eventually return to a healthy state AND deliver outbound packets!
EventualTxRecovery ==
    []<>(macTxState = "Healthy" /\ txDelivered = TRUE)

=============================================================================
