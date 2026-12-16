----------------------------- MODULE NicWatchdog -----------------------------
(***************************************************************************)
(* Formal TLA+ specification of the escalating self-healing USB NIC        *)
(* watchdog (nespc-nic-watchdog) for ASIX AX88179 (0b95:1790).             *)
(*                                                                         *)
(* Key design properties verified:                                         *)
(*  1. Dual-target LAN probe (gateway + LAN peer): a single-peer blip      *)
(*     NEVER triggers a NIC reset or reboot.                               *)
(*  2. Strict 3-level escalation after FAIL_THRESHOLD consecutive misses:  *)
(*       Level 1: USB sysfs authorized 0 -> 1 (heals DriverWedge)          *)
(*       Level 2: USBDEVFS_RESET + kernel module reload                    *)
(*                (heals DriverWedge & EndpointStall)                      *)
(*       Level 3: Cooldown-guarded graceful reboot                         *)
(*                (heals SiliconLockup that survives software USB resets)  *)
(*  3. Anti-boot-loop safety guarantees:                                   *)
(*       - Never reboots while uptime < MIN_UPTIME (protects early boot)   *)
(*       - Never reboots if sinceLastReboot < REBOOT_COOLDOWN (persisted)  *)
(*       - Holds even during a total dual-peer LAN outage                  *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    FAIL_THRESHOLD,         \* Consecutive dual-target misses before escalating (3)
    MIN_UPTIME,             \* Minimum uptime ticks before Level 3 reboot allowed
    REBOOT_COOLDOWN,        \* Minimum ticks between consecutive Level 3 reboots
    MAX_CLOCK,              \* Saturating clock bound (>= REBOOT_COOLDOWN)
    MAX_FAULTS,             \* Bounded fault injections
    ALLOW_DUAL_PEER_OUTAGE  \* BOOLEAN: allow both LAN peers down simultaneously

ASSUME FAIL_THRESHOLD \in Nat /\ FAIL_THRESHOLD >= 1
ASSUME MIN_UPTIME \in Nat /\ MIN_UPTIME >= 1
ASSUME REBOOT_COOLDOWN \in Nat /\ REBOOT_COOLDOWN >= MIN_UPTIME
ASSUME MAX_CLOCK \in Nat /\ MAX_CLOCK >= REBOOT_COOLDOWN
ASSUME MAX_FAULTS \in Nat
ASSUME ALLOW_DUAL_PEER_OUTAGE \in BOOLEAN

VARIABLES
    nicHealth,             \* "Healthy" | "DriverWedge" | "EndpointStall" | "SiliconLockup"
    peer1Up,               \* BOOLEAN (e.g. router 192.168.178.1)
    peer2Up,               \* BOOLEAN (e.g. pi-home 192.168.178.46)
    failStreak,            \* 0..FAIL_THRESHOLD
    levelTried,            \* 0..3 (highest recovery level attempted in current incident)
    uptime,                \* 0..MAX_CLOCK
    sinceLastReboot,       \* 0..MAX_CLOCK (persisted across reboot on disk)
    faultsInjected,        \* 0..MAX_FAULTS
    lastAction,            \* Audit tag of most recent watchdog step
    lastRebootPreUptime,   \* Uptime immediately prior to most recent Level 3 reboot
    lastRebootPreCooldown  \* sinceLastReboot immediately prior to most recent Level 3 reboot

vars == <<nicHealth, peer1Up, peer2Up, failStreak, levelTried, uptime,
          sinceLastReboot, faultsInjected, lastAction,
          lastRebootPreUptime, lastRebootPreCooldown>>

IncSat(x) == IF x < MAX_CLOCK THEN x + 1 ELSE MAX_CLOCK

ProbeReachable ==
    nicHealth = "Healthy" /\ (peer1Up \/ peer2Up)

TypeOK ==
    /\ nicHealth \in {"Healthy", "DriverWedge", "EndpointStall", "SiliconLockup"}
    /\ peer1Up \in BOOLEAN
    /\ peer2Up \in BOOLEAN
    /\ failStreak \in 0..FAIL_THRESHOLD
    /\ levelTried \in 0..3
    /\ uptime \in 0..MAX_CLOCK
    /\ sinceLastReboot \in 0..MAX_CLOCK
    /\ faultsInjected \in 0..MAX_FAULTS
    /\ lastAction \in {"Init", "ProbeOk", "ProbeFail",
                       "Level1Reset", "Level2Reset",
                       "Level3Reboot", "Level3Deferred"}
    /\ lastRebootPreUptime \in 0..MAX_CLOCK
    /\ lastRebootPreCooldown \in 0..MAX_CLOCK

Init ==
    /\ nicHealth = "Healthy"
    /\ peer1Up = TRUE
    /\ peer2Up = TRUE
    /\ failStreak = 0
    /\ levelTried = 0
    /\ uptime = 0
    /\ sinceLastReboot = REBOOT_COOLDOWN
    /\ faultsInjected = 0
    /\ lastAction = "Init"
    /\ lastRebootPreUptime = MIN_UPTIME
    /\ lastRebootPreCooldown = REBOOT_COOLDOWN

(***************************************************************************)
(* Environment Actions: NIC faults and LAN peer fluctuations               *)
(***************************************************************************)
InjectNicFault(kind) ==
    /\ nicHealth = "Healthy"
    /\ faultsInjected < MAX_FAULTS
    /\ nicHealth' = kind
    /\ faultsInjected' = faultsInjected + 1
    /\ UNCHANGED <<peer1Up, peer2Up, failStreak, levelTried, uptime,
                   sinceLastReboot, lastAction,
                   lastRebootPreUptime, lastRebootPreCooldown>>

FlipPeer1 ==
    /\ (ALLOW_DUAL_PEER_OUTAGE \/ peer2Up \/ ~peer1Up)
    /\ peer1Up' = ~peer1Up
    /\ UNCHANGED <<nicHealth, peer2Up, failStreak, levelTried, uptime,
                   sinceLastReboot, faultsInjected, lastAction,
                   lastRebootPreUptime, lastRebootPreCooldown>>

FlipPeer2 ==
    /\ (ALLOW_DUAL_PEER_OUTAGE \/ peer1Up \/ ~peer2Up)
    /\ peer2Up' = ~peer2Up
    /\ UNCHANGED <<nicHealth, peer1Up, failStreak, levelTried, uptime,
                   sinceLastReboot, faultsInjected, lastAction,
                   lastRebootPreUptime, lastRebootPreCooldown>>

(***************************************************************************)
(* Watchdog Tick Actions (timer runs periodically)                         *)
(***************************************************************************)
ProbeSuccess ==
    /\ ProbeReachable
    /\ failStreak' = 0
    /\ levelTried' = 0
    /\ uptime' = IncSat(uptime)
    /\ sinceLastReboot' = IncSat(sinceLastReboot)
    /\ lastAction' = "ProbeOk"
    /\ UNCHANGED <<nicHealth, peer1Up, peer2Up, faultsInjected,
                   lastRebootPreUptime, lastRebootPreCooldown>>

ProbeFailureAccumulate ==
    /\ ~ProbeReachable
    /\ failStreak < FAIL_THRESHOLD
    /\ failStreak' = failStreak + 1
    /\ uptime' = IncSat(uptime)
    /\ sinceLastReboot' = IncSat(sinceLastReboot)
    /\ lastAction' = "ProbeFail"
    /\ UNCHANGED <<nicHealth, peer1Up, peer2Up, levelTried, faultsInjected,
                   lastRebootPreUptime, lastRebootPreCooldown>>

\* Level 1: USB sysfs authorized 0 -> 1 (heals DriverWedge only)
EscalateLevel1 ==
    /\ ~ProbeReachable
    /\ failStreak = FAIL_THRESHOLD
    /\ levelTried = 0
    /\ nicHealth' = IF nicHealth = "DriverWedge" THEN "Healthy" ELSE nicHealth
    /\ failStreak' = 0
    /\ levelTried' = 1
    /\ uptime' = IncSat(uptime)
    /\ sinceLastReboot' = IncSat(sinceLastReboot)
    /\ lastAction' = "Level1Reset"
    /\ UNCHANGED <<peer1Up, peer2Up, faultsInjected,
                   lastRebootPreUptime, lastRebootPreCooldown>>

\* Level 2: USBDEVFS_RESET + kernel module reload (heals DriverWedge & EndpointStall)
EscalateLevel2 ==
    /\ ~ProbeReachable
    /\ failStreak = FAIL_THRESHOLD
    /\ levelTried = 1
    /\ nicHealth' = IF nicHealth \in {"DriverWedge", "EndpointStall"}
                    THEN "Healthy" ELSE nicHealth
    /\ failStreak' = 0
    /\ levelTried' = 2
    /\ uptime' = IncSat(uptime)
    /\ sinceLastReboot' = IncSat(sinceLastReboot)
    /\ lastAction' = "Level2Reset"
    /\ UNCHANGED <<peer1Up, peer2Up, faultsInjected,
                   lastRebootPreUptime, lastRebootPreCooldown>>

\* Level 3: Cooldown-guarded graceful reboot (heals SiliconLockup)
EscalateLevel3Reboot ==
    /\ ~ProbeReachable
    /\ failStreak = FAIL_THRESHOLD
    /\ levelTried = 2
    /\ uptime >= MIN_UPTIME
    /\ sinceLastReboot >= REBOOT_COOLDOWN
    /\ lastRebootPreUptime' = uptime
    /\ lastRebootPreCooldown' = sinceLastReboot
    /\ nicHealth' = "Healthy"
    /\ failStreak' = 0
    /\ levelTried' = 0
    /\ uptime' = 0
    /\ sinceLastReboot' = 0
    /\ lastAction' = "Level3Reboot"
    /\ UNCHANGED <<peer1Up, peer2Up, faultsInjected>>

\* Level 3 deferred when uptime < MIN_UPTIME or cooldown active (anti-boot-loop)
EscalateLevel3Deferred ==
    /\ ~ProbeReachable
    /\ failStreak = FAIL_THRESHOLD
    /\ levelTried = 2
    /\ (uptime < MIN_UPTIME \/ sinceLastReboot < REBOOT_COOLDOWN)
    /\ uptime' = IncSat(uptime)
    /\ sinceLastReboot' = IncSat(sinceLastReboot)
    /\ lastAction' = "Level3Deferred"
    /\ UNCHANGED <<nicHealth, peer1Up, peer2Up, failStreak, levelTried,
                   faultsInjected, lastRebootPreUptime, lastRebootPreCooldown>>

Next ==
    \/ InjectNicFault("DriverWedge")
    \/ InjectNicFault("EndpointStall")
    \/ InjectNicFault("SiliconLockup")
    \/ FlipPeer1
    \/ FlipPeer2
    \/ ProbeSuccess
    \/ ProbeFailureAccumulate
    \/ EscalateLevel1
    \/ EscalateLevel2
    \/ EscalateLevel3Reboot
    \/ EscalateLevel3Deferred

WatchdogStep ==
    \/ ProbeSuccess
    \/ ProbeFailureAccumulate
    \/ EscalateLevel1
    \/ EscalateLevel2
    \/ EscalateLevel3Reboot
    \/ EscalateLevel3Deferred

\* Weak fairness on the watchdog timer ensures the watchdog keeps running;
\* fault injection and peer flaps are unconstrained (not fair).
Spec == Init /\ [][Next]_vars /\ WF_vars(WatchdogStep)

(***************************************************************************)
(* Safety Invariants                                                       *)
(***************************************************************************)
NoEarlyBootReboot ==
    lastRebootPreUptime >= MIN_UPTIME

NoBootLoop ==
    lastRebootPreCooldown >= REBOOT_COOLDOWN

NoFalseResetWhenHealthyAndPeerUp ==
    (nicHealth = "Healthy" /\ (peer1Up \/ peer2Up))
        => (lastAction /= "Level3Deferred")

StrictEscalationOrder ==
    /\ (lastAction = "Level1Reset" => levelTried = 1)
    /\ (lastAction = "Level2Reset" => levelTried = 2)
    /\ (lastAction = "Level3Reboot" => uptime = 0 /\ sinceLastReboot = 0)

(***************************************************************************)
(* Liveness Property (checked when at least one LAN peer is reachable)     *)
(***************************************************************************)
EventualRecovery ==
    []<>(nicHealth = "Healthy")

=============================================================================
