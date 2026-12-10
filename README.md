# Proc.sh — Android Process Monitor

> A single-file Android process monitor. Run `sh Proc.sh` in the MT Manager terminal. It auto-locates adb, discovers the wireless debugging port, pushes the collection engine to the device, and outputs a Top 20 process table (CPU / MEM / SCORE / full command line) at **one frame every 0.5 s**.
>
> `ENGINE_VER=82` · single file, 3246 lines (Layer ① 1992 / Layer ② 828 / Layer ③ 426) · `/system/bin/sh` + awk · no compilation, no app installation

## Table of Contents

- [What It Solves](#what-it-solves)
- [Quick Start](#quick-start)
- [Requirements and Dependencies](#requirements-and-dependencies)
- [Connection Layer: adb, Ports, and Pairing](#connection-layer-adb-ports-and-pairing)
- [How a Frame Is Produced](#how-a-frame-is-produced)
- [Output Specification](#output-specification)
- [Status Card Contract](#status-card-contract)
- [Configuration](#configuration)
- [On-Disk Files and Cleanup](#on-disk-files-and-cleanup)
- [Exit Codes, Failure Semantics, and Troubleshooting](#exit-codes-failure-semantics-and-troubleshooting)
- [Source-Code Verification Findings](#source-code-verification-findings)
- [Maintenance Contract and Verification Checklist](#maintenance-contract-and-verification-checklist)
- [Device Compatibility and Known Limits](#device-compatibility-and-known-limits)
- [Appendix](#appendix)

---

## What It Solves

To watch process resource usage in real time from an on-device Android terminal, you usually either install an app, use `top` (which cannot show full command lines), or need root. `Proc.sh` takes a different approach:

- **Single file, three layers**: one `Proc.sh` embeds the local controller, the remote sh script, and the awk collection program, assembled at runtime via heredoc anchors — no extra program to deploy.
- **Two connection paths**: it prefers "Wireless debugging + adb"; when adb is unavailable it automatically degrades to `su` / `rish` (Shizuku) local direct sampling, with identical collection and display definitions. The wireless path needs no root; local direct sampling needs root or Shizuku.
- **No resident service**: Layer ② is started by `adb -s SERIAL shell sh procmon_remote.sh` and is itself a uid=2000 shell-domain process; `awk`, `tr`, `ps`, and the external clock M are all forked by it and inherit that privilege. Layer ① stays in the app domain to keep terminal interaction, with no need to "restart itself after connecting" or spawn a separate commander process.
- **Full command line first**: NAME takes all arguments from `/proc/PID/cmdline`, with argv0 reduced to the last path segment (basename) and the remaining arguments joined by spaces; the main path does not truncate. Full command line > refresh period > every other optimization.

---

## Quick Start

```sh
sh Proc.sh
```

Runtime order: environment self-check (A) → clean up leftover adb server devices (B0) → auto-discover / brute-force the port → build and push the engine (C) → remote startup probes (D) → first frame (E) → monitoring, until `Ctrl+C` or HUP / INT / QUIT / TERM.

### Scenario 1: Wireless Debugging (recommended, Android 11+)

1. Open "Settings → More settings → Developer options → Wireless debugging"; confirm Wi-Fi is connected and the toggle is on.
2. Choose **`2`** in the menu (first-time pairing): enter the 6-digit WLAN pairing code and the "IP address and port" from the pairing dialog.
3. After a successful pairing the script asks once more for the **connection port**: copy the port at the top of the main Wireless debugging page — **it is not the same as the port in the pairing dialog**; press Enter to try the last successful port, or the hinted port `34351`.
4. Alternatively choose **`1`** in the menu: randomized concurrent brute-force over `30000–49999`; typing a port and pressing Enter during the sweep makes it try that port immediately with priority.
5. After one successful pairing, `PAIRED=1` stays valid long-term and the menu no longer consumes pairing codes; the next run reuses `LAST_OK_PORT` first.

> The pairing port is only for `adb pair`; the connection port comes from the top of the main Wireless debugging page. Mixing the two fails the connection, and the script says so explicitly.

### Scenario 2: Local Direct Sampling (no wireless adb)

When adb is unavailable but `su` or `rish` can obtain uid 0 / 2000 and read `/proc/1/stat`, the script automatically runs the same Layer ② via `su -c` / `rish -c`, skipping wireless debugging. Status card A5 is marked Limited with the reason given; the CPU / MEM / NAME definitions are exactly the same as on the wireless path.

The `menu_loop` return code also drives this path: `return 0` = the brute-force or pairing connected, so the main loop calls `run_monitor` directly; `return 2` = the menu detected `su`/`rish` is available, so the main loop's `|| continue` goes to the next iteration and takes the `run_local_monitor` branch.

### Scenario 3: Repairing the adb Environment

When adb is missing the script does not exit immediately; it stays in the menu and re-probes every round (pairing codes are not consumed and failures are not counted), so no restart is needed once fixed. A2~A4 give the corresponding repair instructions:

| Diagnosis | Action |
| --- | --- |
| `missing_lib` (CANNOT LINK, missing .so) | Put `libbrotlicommon.so`, `libbrotlidec.so`, `libbrotlienc.so`, `libc++_shared.so`, etc. into MT's `.../files/term/lib/` (mode 666); the script patches `LD_LIBRARY_PATH` automatically. Or switch to a statically built adb, or upgrade MT ≥ 2.18.5 for its built-in ADB |
| `noexec` (no execute bit / W^X) | Put adb in `.../files/term/bin/` with mode 755; or upgrade MT ≥ 2.18.5; or use a static build |
| `missing` (not found in PATH or common dirs) | `export ADB_BIN=/absolute/path/to/adb` then rerun; or upgrade MT ≥ 2.18.5 |

---

## Requirements and Dependencies

| Item | Description |
| --- | --- |
| System | Android, `/system/bin/sh` (mksh R59 verified compatible), `/proc` readable |
| Terminal | MT Manager terminal recommended; Termux also works |
| Connection | Either: Wireless debugging + `adb`; or root / Shizuku + `rish` local direct sampling |
| Layer ① tools (MT app domain) | `timeout` / `awk` / `sed` probed individually (A1); **a missing one only degrades, never terminates** |
| Layer ② tools (device shell domain, uid=2000) | `awk -f` (required by Layer ③), `tr`, `ps`, `getconf`, `date`, `sleep` (**must support fractional seconds**, e.g. `sleep 0.001`) |

> **Do not conflate the two execution environments**: Layer ① is the interactive app-domain side in the MT terminal; Layer ② is started by `adb shell` and is a uid=2000 shell-domain process — their PATH and permissions differ. So A1's "awk missing → Harmless" applies only to Layer ①: without awk, shuffling degrades to sequential sharding (zero omissions, zero duplicates, only the order is no longer random; `_bp_stage_shuffle` L1107 branch). Layer ②'s awk *is* the collection engine itself; D5 probes its `getline` capability, and only when unavailable does it degrade to shell per-process collection.

Each of the three A1 tools has its own dedicated why-line: `timeout` missing → **Limited | brute-force speed** (bare connect relies on a 3 s breaker every 10 ports; DROP may slow it down, monitoring is unaffected); `awk` missing → **Harmless | shuffle randomness**; `sed` missing → **Harmless | engine build** (only used to pre-extract the `.awk` copy; Layer ② self-builds it from the embedded `AWK_EOF`). Only when all three are available does it print `A1 工具自检 OK` ("A1 tool self-check OK").

**No** `mknod` / FIFO **needed**: M↔W communicates over two **plain-file mailboxes**; the only requirement is that the directory allows writing regular files (D2 verifies this with a real `: >` probe). Because `/sdcard` is FUSE and does not implement `mknod`, and some ROMs' SELinux even denies `fifo_file:create` in the shell domain, switching the mailboxes to plain files makes those devices work too.

The wireless path additionally needs a working `adb` binary (auto-scanned in PATH and common locations such as MT / Termux / `/data/local/tmp` / `/system/bin`; an absolute path is stored when found).

---

## Connection Layer: adb, Ports, and Pairing

### Port Discovery (4 sources)

| Source | Method |
| --- | --- |
| `ports_from_devices` | Reads `adb devices`; `IP:port` entries first, then other valid serials |
| `ports_from_mdns` | `_adb-tls-connect` / `ipv4:` + `port:` from `adb mdns services` |
| `ports_from_props` | `getprop` keys containing `adb`/`tls` with `port`, excluding `pair` |
| `ports_from_listen` | Ports with state `0A` (LISTEN) in `/proc/net/tcp{,6}`, hex → decimal |

`try_reconnect` order: reuse an existing connection in `adb devices` that passes `verify_target` → `LAST_OK_PORT` → `HINT_PORT=34351` → `IP:port` from devices → mDNS → props → listening ports. After connecting, `settle_connect` runs up to 3 rounds of `shell printf PROCMON_OK` validation; if stale, it self-heals with `kill-server + start-server`.

`verify_target` also compares the remote `getprop ro.serialno` with the locally registered value: a mismatch **only prints one yellow line and does not affect the connection** (to avoid false "wrong device" judgments with multiple devices / emulators).

### Port Brute-Force

Full pipeline per round (L1335–L1392):

1. **Device cleanup**: `adb_purge_stale 1` clears the table + resets the server; on failure skip this round's blind sweep, `sleep 2`, and retry (B3 marked Limited).
2. **Link probe**: one 3 s `adb connect` to `BRUTE_LO`. rc ≥124 means the SYN was DROPped (wireless debugging off / IP temporarily unreachable) → print B3 Degraded + why "auto-reset next round", skip this round. **This step prevents 20,000 ports with 20 s timeouts from dragging the sweep into hours**.
3. **Candidate ports first**: `ports_from_props` + `LAST_OK_PORT` form the candidate list, at most 8 tried; a hit writes `procmon_hit.tmp` and finishes early.
4. **Shuffle and shard**: range `30000–49999` (20,000 ports), awk `srand` Fisher–Yates shuffle then shard by `i % jobs + 1`, **zero omissions, zero duplicates**; the seed is cached per round (`_BP_SEED_ROUND`), so re-running the same round does not produce a different order. Without awk it degrades to sequential sharding with step = `BRUTE_JOBS`; port coverage is unchanged, only the order is no longer random.
5. **Concurrent probing**: default `BRUTE_JOBS=8`; when `PROCMON_JOBS` is not explicitly set, throughput adaptation is enabled (measured ports/sec; switch gears only when gain >5%, reverse direction after 2 consecutive non-improvements, hold for 10 rounds after convergence). Each worker checks the stop signal / 3 s limit every 10 ports; a hit stops everything.
6. **Hit validation and early finish**: `_bp_stage_settle` first `settle_connect`s each user-entered port, then validates worker hits; if fewer than 20,000 ports were tried this round with no hit/user input, it judges "link slowed down or wireless debugging was re-enabled", `sleep 2`, and goes to the next round; otherwise it keeps tuning.

- During the sweep you can type a port and press Enter; an independent reader writes it to the queue and sets the stop signal **without blocking the scan workers**. If stdin is unreadable, only the input box is disabled; the automatic sweep still covers everything (B3 marked Limited).
- On a hit, reap the reader / workers, close fd3, delete temp files, set `LAST_OK_PORT=$hit`, and return 0.

### Device Cleanup (B0)

Cleanup targets: all `${IP}:port` wireless entries (including offline / unauthorized / no permissions / connecting / host / unknown) + any entry whose state is not `device`; **keep** valid devices in state `device` whose serial is not `IP:port` (emulator-5554 / USB serial).

Action chain: per-entry `adb disconnect` → bare `adb disconnect` (disconnect-all fallback) → `kill-server` + `start-server` (clear half-open transports) → re-read `devices` to verify. If residue remains, B0 is marked Degraded with the note "not treated as usable ports". Fixed call sites, exactly three: **startup B0 / brute-force entry / every brute-force round**.

> The "unknown device" shown under system Settings → Wireless debugging → Paired devices is an adbd-side pairing credential record; it does not appear in `adb devices`, adb has no delete API for it, and it does not take part in port brute-forcing — **it is out of cleanup scope**. Both the script and this document state this honestly and do not claim it was cleared.

### Pairing Semantics

`do_pair` first tries `adb pair IP:port CODE`, then `adb pair IP:port` with the code fed via stdin; on success `PAIRED=1`, `sleep 1`, auto-reconnect. Return 0 = paired and connected, 1 = pairing failed, 2 = pairing took effect but auto-discovery found no connection port (fall back to asking the user for the port).

---

## How a Frame Is Produced

### Three-Layer Architecture and the Heredoc Contract

| Layer | Runs at | Responsibility |
| --- | --- | --- |
| ① Local controller process | MT terminal app domain | adb / su location, wireless connect & pairing, port brute-force, engine build & push, session main loop, A~C / F status cards |
| ② Remote sh | `adb shell sh procmon_remote.sh` (uid=2000) or `su -c` / `rish -c` (shell domain, uid 0/2000) | Environment probes, D/E status cards, handshake process W, per-frame collection & layout, screen clear and anomaly summary replay |
| ③ awk program | forked by Layer ② | Reads `/proc` and `/proc/PID/{stat,status,cmdline}`, computes CPU/MEM/SCORE, resolves USER/NAME, emits the header and Top rows |

Layer ② lives inside `<<'REMOTE_EOF'`, Layer ③ inside Layer ②'s `<<'AWK_EOF'`; the two anchor lines and the `# PROCMON_ENGINE_END` sentinel are the basis for build and integrity checks — **renaming, moving, or deleting them breaks resident-engine reuse**. `build_remote` assembles 21 constants into `PARAM_BLOCK` and inserts the 9 mirrored-function groups `MIRROR_SRC` into the block slot `# PROCMON_BLOCK_SLOT` in one pass — no placeholders, no dual string-replacement paths; Layer ① defines the same functions via `eval "$MIRROR_SRC"`.

### The Single Implementation of Frame Period

One frame every 0.5 s, with **output timing commanded solely by the independent clock process M's absolute grid `T0+n×500000us`**. W does not accumulate periods with its own sleep, does not compute the next frame time, does not chase missed deadlines, and does not re-anchor itself; the old self-compensating period mechanism was removed wholesale — not even a degraded fallback for unmet preconditions is kept. If it cannot start, the session ends with rc=71 and zero frames printed.

M↔W does not use blocking reads but "coarse sleep + sequence-numbered mailboxes + fallback polling": GO's receive latency is absorbed by the collection lead and never enters the phase; PAINTGO is fetched by W's first read after waking at `Tn−r̂+3ms` (pure busy-wait was measured to starve M's `date` forks and is disabled); the 1 ms sleep poll only covers the occasional frame where M writes late; the constant offset is compensated by the first-order prediction closed loop on `r̂`.

### The Five-Message Mailbox Handshake

The CMD mailbox is written only by M, the ACK mailbox only by W; every message has the form `seq TOKEN payload...`, replaced atomically via `.tmp+mv`, never deleted. The reader remembers the last processed seq and **consumes only when seq is larger** — the sole defense against message coalescing, frame mixing, and repeated release of "the file still holds the previous message".

| Message (direction) | seq | Validation |
| --- | --- | --- |
| `GO` (M→W) | `2n-1` | W receives: token + `emit/Tn/r̂` all numeric |
| `ACK` (W→M) | `3n-2` | M receives: token + Tn frame number matches + `recv/Tn` numeric |
| `READY` (W→M) | `3n-1` | M receives: token + `ready` numeric |
| `PAINTGO` (M→W) | `2n` | W receives: token only (empty payload) |
| `DONE` (W→M) | `3n` | M receives: token + `recv` frame number matches + `paint/recv` numeric |

Any mismatch or poll timeout (peer died abruptly) terminates immediately with the specific stage name: M writes `.died` with the cause, W goes through `_clk_abort` → rc=70, and no longer treats out-of-order, mixed-frame, or stale messages as a release signal.

### Timeline of One Frame

1. M arrives precisely at `Tn−lead` (`_ck_precise`: coarse-sleep to `CLK_GUARD` us before the target, then up to 40 `_ck_now` bites to lock on), and writes `GO` (carrying `t_emit`, this frame's `Tn`, and the current `r̂`). `lead` rises fast and falls slowly with the previous frame's collection time `proc`, clamped to `250000~400000us`.
2. W receives GO, stamps `t_recv`, replies `ACK` (with `t_recv`, `Tn`). M stamps `t_ack` and gets RTT = `t_ack−t_emit`.
3. W collects: `glob /proc/[0-9]*/stat` → Layer ③ awk (or shell fallback) computes OUT; the `F_A`/`F_B` double buffer alternates per frame as the previous frame's baseline. On completion it replies `READY` (`t_ready`); M gets `proc = t_ready−t_recv`.
4. M waits precisely until `Tn−r̂` to write `PAINTGO`; W sleeps until `Tn−r̂+3ms`, wakes, and takes it on the first read — **OUT in hand, never write to the screen first**.
5. W clears the screen (`\033[H\033[J`), writes the header + Top rows, stamps `t_paint`, replies `DONE`. M gets `err = t_paint−Tn` and `pg = t_paint−t_pgemit`.
6. `r̂` is updated with the first-order prediction `0.3r̂ + 0.7×pg` only when `|err|` exceeds the dead zone `CLK_DEAD=3000us` (clamped to `500~30000us`); the 9-field STAT is persisted; WARN writes only fixed warning categories, and W applies dual dedup by "category changed + at most 2 per session". M-side triggers: any of `proc>240000us` / `RTT>100000us` / `|err|>15000us` / `_ck_miss>0` / `|t_emit−GO|>CLK_JUMP_US`.

**REALTIME clock-change detection**: M compares the "difference of increments between adjacent frames" of the `/proc/uptime` monotonic axis against the wall-clock axis; only exceeding `CLK_JUMP_US=100000us` confirms a clock change → warn, re-anchor the grid at the current time at frame end, and skip `r̂` learning for that frame. A large `|t_emit−GO|` alone only means precise arrival did not lock on; it is not judged a clock change and does not re-anchor, avoiding per-frame false positives on real devices.

### Time Sources Separated by Consumer

| Use | Time source | Failure consequence |
| --- | --- | --- |
| D9 **Clock time source** (frame instants) | `date +%s%6N` (16 digits / 1us) → `+%s%3N` (13 digits / 1ms) → `/proc/uptime` looping microsecond axis; validity judged by reading length | If all three are absent → D11 Failed, rc=71, never enter the monitoring loop |
| D10 **Sampling time source** (frame-over-frame CPU Δt) | Difference of the first field of `/proc/uptime` across two frames; if unreadable or `dt<0.01 / dt>60`, use the `dt_fb=0.5s` constant | CPU numbers no longer reflect the measured interval; **frame instants are unaffected** |

Both may read the same file, but one takes an absolute value to sit on the grid and the other takes a difference as a divisor; their precision and failure consequences are independent. `dt_fb` is a numeric-divisor fallback, **not a frame-period mechanism**.

Measured time-source resolution (from source comments): `date6` frame interval σ≈3.3ms; `date3` σ≈3.2ms, mean phase error ≈1.5ms; `uptime` σ≈7.6ms, mean phase error ≈2.3ms, peak 10ms.

### Priority and Throttling

- In the 9 mirrored-function groups, `_nice20_group` / `_n20_tick` set normal processes in this process group to NI=-20, skipping real-time scheduled processes; they stay silent while the status signature is unchanged and pull back immediately on degradation.
- In the Layer ② main loop the nice recheck is **mandatory on the first frame, then once every 10 frames (5 s)**; if a process is found not at -20, only 2 consecutive frames of rechecks are added (bounded; it never degrades into a full `/proc` scan every frame).

> **Layer ②'s `while :` has no normal exit**: every `break` follows `_clk_abort`, and the loop ends with `_clear` → `exit 70`. There are only two normal ways to finish — a signal trap (`_clear; exit 0`) or a precondition failure `exit 71`. So MON_RC=0 always means "user interrupted", never "it finished".

---

## Output Specification

The header looks like this (`PID 7` / `CPU·MEM 6` / `USER 18` / `SCORE` = header length +4 / `NAME` last column zero width):

```
PID     USER                CPU     MEM   SCORE (CPU+MEM)/2  NAME  R:3
```

| Column | Definition |
| --- | --- |
| PID / USER | USER is recomputed every frame from the second field of `Uid:` in `/proc/PID/status`. `u = q×100000 + ap`: `ap∈[10000,19999]` → `u{q}_a{ap-10000}` (apps; on a single user, `u0_aXXX`); **`ap∈[90000,99999]` → `u{q}_i{ap-90000}` (isolated process)**; other uids are looked up via `ps -A -o PID,USER` → `ls -ld /proc/<pid>` → 6 passwd paths to get a name, first stripping any existing `uN_` prefix and then re-adding `q`; **if not found, return the plain numeric uid**; results go into `procmon_uidmap` for reuse across frames and sessions |
| CPU | `Δ(utime+stime)/dtk×100`, where `dtk = tot_c−tot_p` and requires `dtk ≥ NCPU` and `dtk < tot_c`; otherwise fall back to `Δ/(CLK_TCK×dt)×100/NCPU`. No clamp at 100; 2 decimal places |
| MEM | `RSS(stat field 24)×PAGESZ/1024 / MemTotal×100`; MemTotal is actually read from `/proc/meminfo` every frame, overriding the injected value; 2 decimal places |
| SCORE | `(CPU+MEM)/2`; insertion sort maintains the Top `TOPN=20` |
| NAME | **Three-tier sources**: ① concatenated-stream cmdline (main path: one `cat` of at most 20 cmdlines + 20 sentinel files + one toybox `tr`, reducing 20 per-PID forks to 3: sh / cat / tr); ② `proc_arg0()` fetching argv0 per PID; ③ `[comm]` fallback, counted. `tr`'s SET1 lists all 32 bytes `\000..\037` individually; in SET2 **`\000→\001` (still the argv boundary)** and the other 31 → `?` (toybox does not expand `\ooo-\ooo` ranges). `args_strip()` takes argv0's **last path segment (basename)**, joins the remaining arguments with spaces, and removes trailing empty arguments and trailing spaces. The main path does not truncate by length; **only tiers ② and ③ truncate via `fit(..., name_max)`**; `NAME_MAX=3072` is only a degraded fallback |

**Coloring rules**

- **Red**: `CPU≥90` or `MEM≥70` → all 6 fields of the row red.
- **Yellow**: not red, not the first frame, this PID appeared in the previous frame, and after crossing the `CPU>50` or `MEM>30` gate, a column's frame-over-frame change rate is strictly `>70%` → **only that column** is yellow (CPU / MEM / SCORE judged independently).
- R-state processes get a `>` before NAME in reverse video; the header's last column `R:n` is the number of R-state processes in this frame.

**Collection and Degradation**

- `COLLECT=awk`: the `awk getline` fast path — main-loop glob + getline, zero forks at C-level open; if unavailable, degrade to `_shell_collect`, which reads stat files one by one and joins lines with TAB, with exactly the same CPU/MEM/NAME definitions; the extra time is absorbed by the GO lead (D5 marked Limited).
- The awk output's first line is `@D hit_count fallback_count`; Layer ② strips it and turns it into E2: `arg0_hit` = rows that got a cmdline or proc_arg0, `arg0_fall` = rows that fell back to `[comm]` (kernel threads / zombies have empty cmdlines; `comm` is capped at 15 chars by the kernel). When fallback rows > 0, E2 is marked Degraded; the remaining rows are still displayed without limit.
- A non-zero awk rc is printed to stderr immediately (0 = normal / 127 = command missing / 2 = syntax error / 141 = SIGPIPE); if OUT is empty, the previous frame is kept, the screen is neither cleared nor blanked, and E3 Degraded is printed.

**Screen Clearing and Summary Replay**

The first frame's screen clear erases groups A~D. Layer ② takes a snapshot `_WARM_SNAP` of remote non-OK cards at the start of the round; Layer ① writes the full text of A~C non-OK cards into `$ENGINE_DIR/procmon_l1_anom.txt` before pushing the engine each session (both the wireless and local-direct-sampling paths write it). On the frame that actually clears the screen for the first time, an anomaly-count line is printed before the table, and the anomalies are replayed one by one after the table in two sections, "Remote startup phase" + "Local startup phase"; the two sections are independent, and either being empty does not affect the other.

When the engine directory is unwritable, Layer ① silently skips and Layer ② still replays only the remote section; if Layer ②'s TMPD falls back to another directory, `_l1f` still points to the preferred `TMPD_PREF` and is skipped if unreadable, without affecting frame output. **If awk produces no output on the first frame, the screen is not cleared; the 2nd frame clears it, and no diagnostics are lost**. Group E status cards are printed after the clear; runtime failure lines go to the screen immediately and do not enter the startup-phase summary.

---

## Status Card Contract

Before normal monitoring begins, **six groups A~F with 32 numbered cards** are printed in execution order. For any non-OK line, the **next non-empty line** must be immediately adjacent to `└ 【致命度｜对影响对象：后果】` (literally: `└ [Severity | Impact target: consequence]`), with no `case` / `fi` in between.

The source actually uses **5 status values**: `OK` (40 times, no why), `降级` (Degraded, 30), `失败` (Failed, 20), `修复` (Repaired, 3: A4 library patch / C2 engine rebuild / D3 environment-cache rebuild), `跳过` (Skipped, 3: A3 no adb, server not started / A4 no adb, no library patch needed / B1 taking local direct sampling). **Repaired and Skipped must also be immediately followed by a why**; of all 96 `_warm` calls there are 56 non-OK cards, and a line-by-line scan confirms **56/56 are immediately followed by a why, 0 violations**.

| Severity | Meaning |
| --- | --- |
| `致命` (Fatal) | The current path terminates |
| `受限` (Limited) | Can continue, but with loss of capability / precision / completeness |
| `无碍` (Harmless) | Functionally equivalent; only location or method differs |

| Group | Numbers | Checks (in execution order) |
| --- | --- | --- |
| A Local startup | A1–A6 | Tool self-check / ADB location / ADB server / Dependency repair / Startup verdict / Local priority |
| B Connection | B0–B3 | Device cleanup / Auto-connect / Manual connect / Brute-force channel |
| C Engine push | C1–C4 | Engine dir / Engine integrity / Path escaping / Push channel |
| D Remote startup | D1–D13 | Fine-grained wait / Snapshot dir / Environment params / Engine files / Collection channel / Process readability / Remote priority / Ready scale / Clock time source / Sampling time source / External module / Clock sync / Frame phase |
| E First frame | E1–E4 | First-frame compute / Name source / Frame output / Output instant |
| F Session outcome | F1 | Session result |

There are exactly 32 impact targets, matching every `_warm_why` call verbatim — none may be invented; see **Appendix A** at the end for the full list. The same number can appear multiple times in one session (e.g. D11 OK then Failed); each occurrence decides whether it carries a why based on its own status.

**Idempotency**: repeating a unit has the same side effects as running it once. Pure computation functions (`_trim` / `is_port` / `_strrep` / `_ck_diff`…) depend only on their inputs; build substitutions (`_insert_block` mark consumed / `_build_param_block` / `_engine_intact` resetting `_EI_OK` each time) are byte-identical; all file writes are overwrites (engine / `procmon_env` / `uidmap` / `l1_anom` / `CLK_STAT` and the CMD/ACK mailboxes all use `.tmp+mv` atomic replacement; mailboxes dedup by monotonically increasing seq, never append, never delete); `cleanup` / `_clk_cleanup` are reentrant.

Three easy break points are closed once more inside the functions themselves, without relying on caller guards: `_bp_stage_reader` keeps only one reader (otherwise orphan processes fight over fd3), `_clk_abort` diagnoses only once (otherwise D11+why accumulates twice), `adb_purge_stale`'s quiet=0 B0 card prints only once while cleanup still runs, and `_clear` returns immediately on signal reentry.

Accumulating types are by design, not defects: `_WARM_ANOM` / `_WARM_N` / `_F71` / `_round` / `FAIL` / BRUTE rounds increment semantically; the main loop resets `_WARM_BOOT` each round to prevent cross-round accumulation, and `_WARM_SHOWN` / `_E_SHOWN` / `_n20_sig` / WARN content comparison prevents per-frame replay. Time sampling functions (`_ck_now` / `_now_ms`) advance with the clock and are explicitly excluded.

---

## Configuration

### Environment Variables

| Variable | Default | Effect |
| --- | --- | --- |
| `ADB_BIN` | empty | Before running, `export ADB_BIN=/absolute/path/to/adb`; takes priority over auto-scan |
| `PROCMON_JOBS` | `8` | Number of concurrent brute-force workers; **setting it explicitly disables adaptation** (`JOBS_AUTO=0`) and pins this value |

When adb is missing dynamic libraries, the script automatically adds MT / Termux lib dirs to `LD_LIBRARY_PATH` and retries (A4 marked Repaired).

### 21 Injected Constants (PARAM_BLOCK)

`_build_param_block` produces **21 constants = 2 explicit assignments (`INTERVAL` / `EXT_CPU`) + 19 loop assignments**; one extra line `TMPD_PREF='$_EP_SQ'` is appended (**a path, not one of the 21 constants**), for 22 assignment lines total. Changes are written into the persisted Layer ②, so **`ENGINE_VER` must also be bumped**.

| Constant | Value | Meaning |
| --- | --- | --- |
| `INTERVAL` / `ITV_US` | `0.5` / `500000` | Target frame interval / grid period in us |
| `EXT_CPU` / `EXT_MEM` | `90` / `70` | Whole-row red thresholds |
| `WARN_CPU` / `WARN_MEM` | `50` / `30` | Frame-over-frame yellow gates |
| `REL_PCT` | `70` | Frame-over-frame change rate threshold % |
| `TOPN` / `NAME_MAX` / `USER_W` | `20` / `3072` / `18` | Top row count / NAME degraded fallback / USER column width |
| `ENGINE_VER` | `82` | Resident engine version stamp |
| `CLK_L0` / `CLK_DEAD` / `CLK_GUARD` | `5000` / `3000` / `4000` | `r̂` initial value / dead zone / coarse-sleep margin in us |
| `CLK_ABORT_RC` / `CLK_NOSRC_RC` | `70` / `71` | Handshake aborted / clock preconditions unmet |
| `CLK_JUMP_US` | `100000` | Wall-clock jump detection threshold in us |
| `CLK_LEAD_MIN` / `CLK_LEAD_MAX` / `CLK_LEAD_MARGIN` | `250000` / `400000` / `80000` | GO lead lower bound / upper bound / margin in us |

Line 22 is `TMPD_PREF='$_EP_SQ'`: Layer ②'s preferred snapshot directory, taken from `ENGINE_DIR`, with single quotes already escaped by `_esc_paths` into the `'\''` sequence; it is likewise injected into Layer ② but is a path, not a threshold constant.

Layer ① also has constants that are not injected: `HINT_PORT=34351`, `BRUTE_LO=30000` / `BRUTE_HI=49999`, `MAX_FAIL_HINT=3`, `IP=127.0.0.1`, and the color sequences.

### Layer ② Local Clock Constants (not in PARAM_BLOCK)

| Constant | Value | Use |
| --- | --- | --- |
| `CLK_POLL_GO` / `CLK_POLL_FINE` | `0.005` / `0.001` | W's coarse poll for GO / fine poll for PAINTGO·ACK·READY·DONE |
| `CLK_MAX_GO` / `CLK_MAX_FINE` / `CLK_MAX_PG` | `300` / `1200` / `700` | 1.5s / 1.2s / 0.7s poll timeouts |
| `CLK_MBX_GUARD` / `CLK_PG_LATE` | `20000` / `3000` | Coarse-sleep lead / W's wake bias for PAINTGO, in us |

The busy-wait parameters are kept but all passed as 0 (600 busy-wait iterations were measured to starve M's `date` forks, pushing σ from 6.5ms to 7.6~22.8ms).

### 9 Mirrored-Function Groups (MIRROR_SRC)

`_n20_run` / `_n20_members` / `_n20_apply` / `_n20_scan` / `_nice20_group` / `_n20_tick` / `_warm` / `_warm_why` / `_warm_grp`. Layer ① defines them via `eval`, Layer ② inserts the single source at build time; structurally the two copies cannot diverge.

---

## On-Disk Files and Cleanup

Three independent fallback chains:

| Use | Preferred | Fallback order |
| --- | --- | --- |
| `ENGINE_DIR` (Layer ① engine on disk) | `$SELF_DIR` | `/data/local/tmp` → `/sdcard/Download` → `$PWD` → `/tmp` |
| `TMPD` (Layer ② snapshots / mailboxes) | `TMPD_PREF` (= ENGINE_DIR) | `/data/local/tmp` → `/sdcard/Download` → current dir `.` |
| Brute-force temp dir | `$SELF_DIR` | `/data/local/tmp` |

Exact trigger chain for `ENGINE_NOFILE`: when all candidate directories are unwritable, `ENGINE_DIR` **first falls back to `$SELF_DIR`** and prints C1 Degraded; only afterwards, if `procmon_remote.sh` cannot be written (the file is empty), is `ENGINE_NOFILE=1` set, C2 Degraded printed, and the switch made to feeding via stdin. It is not "set immediately upon detecting an unwritable directory".

| File | Use |
| --- | --- |
| `procmon_remote.sh` | Layer ② resident engine; first line `# PROCMON_ENGINE_VER=82` |
| `procmon_engine.awk` | Layer ③ copy; last line `# PROCMON_ENGINE_END` |
| `procmon_l1_anom.txt` | Full text of Layer ① A~C non-OK cards, replayed after the first screen clear |
| `procmon_env` | Cache of `CLK / NCPU / MemTotal / PAGESZ`; reused on a hit with valid fields, rebuilt on bad values |
| `procmon_uidmap` | uid→name cache; re-queries ps / ls / passwd only for missing entries |
| `procmon_$$.a.tmp` / `.b.tmp` | Double-buffered baselines alternating per frame (pid→ticks plus 7 fields) |
| `procmon_nul_sep` | 3-byte `NUL+DEL+NUL` stream sentinel; if it cannot be created, TSEP is empty and awk falls back automatically |
| `procmon_clk_$$.{cmd,ack,stat,warn,died}` | CMD / ACK mailboxes, 9-field STAT, warning categories, M's death cause |
| `procmon_clk_$$.cmd.tmp` / `.stat.tmp` | `.tmp+mv` atomic-replacement intermediates for `_mbx_send` and STAT; `_clk_cleanup` reclaims them in one pass with `procmon_clk_*` |
| `procmon_hit.tmp` / `procmon_in.tmp` / `procmon_stop.tmp` / `procmon_b*.tmp` / `procmon_c*.tmp` | Brute-force hits, user input queue, stop signal, shards and counters |

After `procmon_l1_anom.txt` is written it is `chmod 666` (L2954) so Layer ② can read Layer ①'s anomaly text across permission boundaries; a rebuilt `procmon_remote.sh` is likewise `chmod 666`.

**Engine reuse (the two checks have different item counts — do not mix them up)**:

| Location | Check | Result |
| --- | --- | --- |
| Layer ① `_engine_intact` (L2840) | **3 items**: first line `# PROCMON_ENGINE_VER=N` + last-line sentinel + **line count >100** | Only if both the main script and `.awk` are intact is C2 "reuse"; otherwise rebuild (pre-extract `.awk` when sed is available) |
| Layer ② D4 (L2018) | **2 items**: first-line version stamp + last-line sentinel | Intact → D4 OK "reuse"; otherwise self-build from the embedded `AWK_EOF` and mark "Degraded + Harmless \| engine source" |

Layer ② does not check the line count because it only validates the awk copy it will load with `-f`; Layer ① additionally guards against "half-written files".

**Cleanup semantics**: `cleanup` reclaims background jobs and temporary state (last/curr_proc_stats.txt, `procmon_*.tmp`, `.procmon_probe*`) and **does not touch the resident engine**; `_clk_cleanup` clears, by PID, this session's `procmon_clk_*` plus historical ones that have disappeared from `/proc` or are in state Z, keeping files of other live instances so that a reconnect window cannot delete the other side's mailboxes by mistake. The signal trap (`INT TERM HUP QUIT`) owns cleanup exclusively; Layer ② **installs no EXIT trap** — a command-substitution subshell running trap 0 would delete the baselines and permanently break frame-over-frame CPU and yellow change rates.

---

## Exit Codes, Failure Semantics, and Troubleshooting

| rc | Meaning | Follow-up action |
| --- | --- | --- |
| `0` | Layer ② signal trap `_clear; exit 0`, MON_RC=0 | The main loop prints `F1 会话结果 OK` with "会话结束（用户主动中断）" ("session ended, user interrupted") → `exit 0`, no reconnect |
| `129` / `130` / `131` / `143` | Return codes of `adb shell` when Layer ② is killed by a signal the trap did not catch; or Layer ① itself receives INT/TERM/HUP/QUIT | `run_monitor` / `run_local_monitor` call `_bye` directly → `exit 0`, **no F1** |
| `70` `CLK_ABORT_RC` | Handshake broken / mailbox poll timeout | W-side `_clk_abort` diagnosis (including M's death cause or "no cause left: SIGKILL / system reaped / .died unwritable") → F1 "monitoring interrupted" → reconnect after 1 s |
| `71` `CLK_NOSRC_RC` | Clock preconditions unmet: no time source / `sleep` without fractional seconds / CMD·ACK mailbox directory cannot write regular files | D11 Failed with probe path and errno, never enters the monitoring loop, zero frames; `_F71` saturates at 2, and **2 consecutive** occurrences stop auto-reconnect, print repair guidance, and finish with `exit 0` |
| Other non-zero <128 | Transient push-channel or remote-session error | C4 degrades to re-feeding the same script via stdin, one retry; if it still fails, give up this round and reconnect after 1 s |

70 / 71 are explicitly excluded from C4's 1..127 "push channel failed, re-feed stdin" branch; other transient errors still `sleep 1` and reconnect.

### Common Troubleshooting

| Symptom | Check first | Action |
| --- | --- | --- |
| Stuck in the menu, adb unavailable | A2's `ADB_DIAG` and `ADB_PROBE_LOG` | Follow [Scenario 3](#scenario-3-repairing-the-adb-environment) to add .so / 755 / `ADB_BIN`; every round re-probes automatically once fixed |
| `offline` / `unauthorized` | `fail_hint`'s `adb devices` output | unauthorized → choose 2 to re-pair; offline → toggle wireless debugging off and on (the connection port changes), copy the new port |
| Paired but cannot connect | Whether the pairing-dialog port was entered as the connection port | The connection port is at the top of the main Wireless debugging page; the two differ, and the script rejects identical values |
| Continuous rc=71, no frames | D1 `sleep`, D2 snapshot dir, D9 `date`, D11 errno | Layer ② is already shell(2000) and CMD/ACK are plain files — **mknod is not needed**; check that the directory allows writing regular files + `.tmp` + `mv` |
| rc=70 with repeated reconnects | The "M-side cause" in the D11 failure card | Check whether `procmon_clk_$$.died` names a specific stage: GO/ACK/READY/PAINTGO/DONE |
| Screen never refreshes / previous frame kept | E3 Degraded + awk rc on stderr | 0 = normal / 127 = command missing / 2 = syntax error / 141 = SIGPIPE; the next frame still refreshes on the external clock |
| NAME shortened, with `[comm]` | E2 fallback row count | Kernel threads / zombies have empty cmdlines; the fallback is capped at 15 chars by the kernel; other rows are still displayed without limit |
| CPU numbers no longer reflect the measured interval | D10 "/proc/uptime unreadable" | Δt permanently uses `dt_fb=0.5s`; frame instants are unaffected |

Suggested troubleshooting order: D1 → D2 → D9 → D11 → the 9 fields of `CLK_STAT` (`t_emit / t_recv / t_ack / t_paint / Tn / err / RTT / proc / r̂`).

---

## Source-Code Verification Findings

This version did a block-by-block close read + static analysis of all 3246 lines of `Proc.sh` (extracting every function definition, all 96 `_warm` calls, 56 `_warm_why` calls, all `exit` / `trap` / file writes, and heredoc boundaries), plus machine checks of the contracts claimed in the header comments. Findings:

| Check | Result |
| --- | --- |
| Layer sizes | Layer ① 1992 lines / Layer ② 828 lines / Layer ③ awk 426 lines; 72 function definitions (59 in Layer ①, 13 native in Layer ② + 9 injected mirrored groups) |
| Status card numbers | ✅ 32, matching the header declaration |
| Impact targets | ✅ The header's 32 items are **verbatim identical** to the 32 used by the source's 56 `_warm_why` calls ("Connection" used 3 times, every other one once) |
| why adjacency contract | ✅ All 56 non-OK cards scanned one by one; **56/56 have `_warm_why` as the next non-empty line, 0 violations** |
| Severity distribution | Limited 24 / Harmless 16 / Fatal 16 |
| Idempotency guards | ✅ All 19 dedup/reset points present (`_PG_B0_SHOWN`, `_CLR_DONE`, `_clk_broken`, `_n20_sig`, `_WARM_SHOWN`, `_E_SHOWN`, `_E4_N`, `_ck_last_warn`, `_BP_SEED_ROUND`, `_bp_ufseen`, `_F71`, `_WARM_BOOT`…) |
| Layer ② main loop exits | ✅ `while :` has no normal `break`; every break follows `_clk_abort`, and the only endings are the signal trap / rc=70 / rc=71 |

In short: **every statically verifiable claim in the source's header comments holds**. In this pass, 15 precision issues in the previous two README versions were found and fixed, concentrated in five categories — "Layer ①/Layer ② environment conflation", "check-item count conflation", "actual NAME/USER definitions", "brute-force pre-stages", and "exit-code branches" — with per-item evidence in the companion 《源码深度核对报告.md》 (Source Deep-Verification Report) in the same directory.

Parts not confirmed: 《当前规格说明.md》 (Current Specification), referenced at source L140–L142, was not part of this input; the σ and phase-error figures at L2545 / L2547 come from the author's historical measurements and were not re-run on any device for this pass; items such as "2 consecutive rc=71" and "WARN at most 2 per session" are runtime states, for which only the existence of the logic was statically confirmed. Real-device semantics (mksh R59 / one-true-awk / toybox 0.8.15) likewise come from the source's build-verification records and were not recompiled or re-verified.

---

## Maintenance Contract and Verification Checklist

Check every item before changing the code:

- Changing Layer ② / Layer ③ **behavior or even comment text inside the heredoc** requires bumping `ENGINE_VER`; otherwise the resident engine keeps reusing the old copy by version stamp (comments are written into the persisted engine too).
- Changes to Layer ②'s `_warm*` mirrors must be synced in both copies; a new constant requires both an assignment line in `_build_param_block` and a Layer ② variable reference; no placeholders or dual string-replacement paths may be introduced.
- Adding or removing `_warm_why` impact targets must be synced with the header's 32 declarations and the companion specification list; any new function that prints status cards or writes shared state must bring its own repeat-call guard or accumulation reset point.
- Device cleanup belongs only in Layer ①'s connection layer; any added or changed call site must cover all three places: "startup B0 / brute-force entry / every brute-force round".
- If a companion self-monitoring script exists, its `[READ]` wording must be kept in sync with the display definitions.

**Recommended Verification Checklist**

1. `sh -n Proc.sh` syntax check; first-line version stamp matches `ENGINE_VER`.
2. The two anchor lines `REMOTE_EOF` / `AWK_EOF` and the last line `# PROCMON_ENGINE_END` have not moved.
3. Two consecutive runs: status cards do not accumulate duplicates, the engine is reused (C2 OK), `_WARM_BOOT` resets each round.
4. Disconnect the network / kill the adb server / change the system clock; verify auto-reconnect and the "time source jumped, grid re-anchored" warning.
5. Force a D11 precondition failure (break the `sleep` probe or TMPD permissions); confirm rc=71, zero frames, and that reconnect stops after 2 consecutive occurrences.
6. Force a handshake failure (delete the CMD mailbox); confirm rc=70, D11 with a specific stage name, and reconnect after 1 s.
7. The 9 `CLK_STAT` fields converge over time; `WARN` does not flood the screen every frame.
8. If awk produces no output on the first frame, the 2nd frame clears the screen, and both the A~C and remote anomaly summaries are replayed.

《当前规格说明.md》 (Current Specification), referenced by the script's header comments, is the companion specification document (§2 status card contract, §5 clock, §8 device compatibility, §10 maintenance contract, §11 verification, §15 source build evidence, Appendices A~E). **If that document is absent from the repository, the `Proc.sh` header comments are authoritative**.

---

## Device Compatibility and Known Limits

**Source build evidence** (mksh R59 / one-true-awk / toybox 0.8.15):

- mksh `$(( ))` is 32-bit signed: `$((0x7fffffff+1)) = -2147483648`; timing uses a small-range looping microsecond axis built by string trimming to avoid large-number overflow, and `_ck_ltrim0` strips leading zeros so `08` is not parsed as an invalid octal.
- one-true-awk's `sprintf("%c",0)` returns an empty string (POSIX leaves it undefined); NUL detection uses a `length(NUL)==1` check plus a per-character scan fallback, with `\001` / `\033` written as POSIX `\ddd` literals.
- toybox `tr` does not expand `\ooo-\ooo` escape ranges; SET1 lists all 32 bytes individually and SET2 is the same length.
- Color sequences are gated on `length(esc)==1`; otherwise all are emptied.

**Known Limits**

- The frame period has **no degraded fallback**: if the time source, fine-grained wait, or mailbox directory is unmet, the session ends with rc=71 and zero frames; no other period mechanism substitutes for it.
- The "unknown device" pairing credential in system settings cannot be deleted via adb, and the script does not claim it was cleared.
- Control characters in NAME are normalized by `tr` into printable characters — **not byte-for-byte verbatim**.
- `sleep` must support fractional seconds; missing `timeout` / `sed` takes a degraded path rather than exiting with an error.
- When `awk getline` is unavailable, collection time rises and is absorbed by the GO lead; the frame period is still dictated by M's absolute grid.

---

## Appendix

### Appendix A: Impact Target List (32 fixed entries)

Literal `_warm_why` argument strings, kept verbatim; English gloss in parentheses.

`连接` (Connection) · `自动连接` (Auto-connect) · `进入监测` (Entering monitoring) · `连接路径` (Connection path) · `碰撞速度` (Brute-force speed) · `碰撞期手工输入` (Manual input during sweep) · `洗牌随机性` (Shuffle randomness) · `引擎构建` (Engine build) · `引擎位置` (Engine location) · `引擎来源` (Engine source) · `下发通道` (Push channel) · `路径表示` (Path representation) · `启动耗时` (Startup time) · `快照位置` (Snapshot location) · `采集速度` (Collection speed) · `采集数据` (Collected data) · `调度优先级` (Scheduling priority) · `NAME 完整性` (NAME completeness) · `ADB 定位` (ADB location) · `本帧` (This frame) · `本轮碰撞` (This brute-force round) · `本轮监测` (This monitoring round) · `本次输入` (This input) · `本次选择` (This choice) · `本次会话` (This session) · `本次配对` (This pairing) · `本次连接` (This connection) · `碰撞路径` (Brute-force path) · `时钟时源` (Clock time source) · `采样时源` (Sampling time source) · `外源模块` (External module) · `帧相位` (Frame phase)

### Appendix B: Status Card Number Index

`A1` Tool self-check · `A2` ADB location · `A3` ADB server · `A4` Dependency repair · `A5` Startup verdict · `A6` Local priority
`B0` Device cleanup · `B1` Auto-connect · `B2` Manual connect · `B3` Brute-force channel
`C1` Engine dir · `C2` Engine integrity · `C3` Path escaping · `C4` Push channel
`D1` Fine-grained wait · `D2` Snapshot dir · `D3` Environment params · `D4` Engine files · `D5` Collection channel · `D6` Process readability · `D7` Remote priority · `D8` Ready scale · `D9` Clock time source · `D10` Sampling time source · `D11` External module · `D12` Clock sync · `D13` Frame phase
`E1` First-frame compute · `E2` Name source · `E3` Frame output · `E4` Output instant
`F1` Session result

### Appendix C: Glossary

| Term | Meaning |
| --- | --- |
| M / W | External clock process (forked by Layer ②) / Layer ② handshake main process |
| CMD / ACK | Two plain-file mailboxes; M writes only CMD, W only ACK |
| GO / PAINTGO | M's "start collecting" / "allowed to paint" release signals |
| `r̂` | First-order prediction of the release→paint constant offset; closed-loop phase compensation |
| `lead` | GO lead, adaptive to collection time, clamped to 250~400ms |
| `dt_fb` | Numeric fallback constant for frame-over-frame CPU Δt; not a frame-period mechanism |
| `F_A` / `F_B` | Double-buffered baseline files alternating per frame |
| STAT | The 9-field timing detail M persists each frame |
| TMPD / ENGINE_DIR | Layer ② snapshot dir / Layer ① engine-on-disk dir (different fallback chains) |

---

*This README is compiled from the `Proc.sh` (ENGINE_VER=82) source; behavior is authoritative per the source and its header comments.*
