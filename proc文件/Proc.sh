#!/system/bin/sh
# ==========================================================================
# Proc.sh - Android Process Monitor - ENGINE_VER=82
#
# Run: execute `sh Proc.sh` in the MT terminal. One file holds three layers, separated by heredoc boundaries:
#   Layer ① local controller: adb / su location, wireless debugging connection, port discovery and pairing,
#       engine build and push, session main loop, A~C and F status cards.
#   Layer ② remote sh (adb shell or su -c): environment probes, D/E status cards, clock
#       handshake process W, per-frame collection and layout, screen clear and anomaly summary replay.
#   Layer ③ awk program: reads /proc and /proc/PID/{stat,status,cmdline},
#       computes CPU / MEM / SCORE, resolves USER / NAME, outputs the header and Top rows.
#   Layers ②/③ live inside build_remote's <<'REMOTE_EOF'; Layer ③ is nested inside Layer ②'s
#   <<'AWK_EOF'. The two anchor lines and the `# PROCMON_ENGINE_END` sentinel are the basis for build
#   and integrity checks; renaming, moving, or deleting them breaks resident-engine reuse.
#
# [The only implementation of frame period] One frame every 0.5s, with output timing commanded solely by the independent clock process M's absolute grid T0+n×500000us.
#   Layer ② W does not sleep on its own, does not compute the next frame time, does not chase missed deadlines, and does not re-anchor itself
#   (only M, on a REALTIME jump beyond CLK_JUMP_US, re-anchors the grid at frame end with the current time and skips that frame's r̂ learning);
#   the old self-compensating period mechanism was removed wholesale, with not even a degraded fallback for unmet preconditions kept -
#   if it cannot start, the session ends with rc=71 and zero frames printed. M↔W does not rely on blocking reads but on
#   "coarse sleep + sequence-numbered mailboxes + fallback polling": GO's receive latency is absorbed by the collection lead and never enters the phase;
#   PAINTGO is fetched by W's first read after waking at Tn−r̂+3ms (pure busy-wait was measured to starve M and is disabled),
#   the 1ms sleep poll only covers frames where M writes late;
#   the constant offset is compensated by the r̂ first-order prediction closed loop.
#
# [Time sources separated by consumer] D9 clock time source (M's date +%s%6N (16 digits, 1us) ->
#   +%s%3N (13 digits, 1ms) -> /proc/uptime looping microsecond axis; validity judged by reading length)
#   governs frame instants; D10 sampling time source (difference of the first field of /proc/uptime across two
#   frames, falling back to the dt_fb=0.5s constant when unreadable or dt<0.01 / dt>60) governs CPU frame-over-frame Δt. Both may
#   read the same file, but one takes an absolute value to sit on the grid and the other takes a difference as a divisor; their
#   precision and failure consequences are independent. dt_fb is a numeric-divisor fallback, not a frame-period mechanism.
#
# [Status card contract] Before normal monitoring, six groups A~F with 32 numbered cards are printed in execution order:
#   A local startup / B connection / C engine push / D remote startup / E first frame / F session outcome.
#   For a non-OK line, the **next non-empty line** must be `└ [Severity | on Impact target: consequence]` (immediately adjacent,
#   with no case / fi in between); three severity levels (Fatal = current path terminates, Limited = can continue but with
#   capability / precision / completeness loss, Harmless = functionally equivalent, only location or method differs); impact targets fixed
#   at 32, matching every _warm_why call verbatim. The same number may appear multiple times in one session
#   (e.g. D11 OK then Failed); each occurrence decides whether it carries a why based on its own status.
#
# [Screen clear and summary] The first frame's clear erases groups A~D. Layer ② takes a remote non-OK snapshot at round start; Layer ①
#   writes the full text of A~C non-OK cards into $ENGINE_DIR/procmon_l1_anom.txt before each session push
#   (both the wireless and local-direct-sampling paths write it); Layer ② replays it in two sections alongside the remote snapshot on its first clear.
#   When the engine dir is unwritable Layer ① silently skips and Layer ② still replays only the remote section; if Layer ②'s TMPD
#   falls back to another directory, _l1f still points to the preferred directory and is skipped if unreadable, without affecting frame output.
#   If awk produces no output on the first frame the screen is not cleared; the 2nd frame clears it and no diagnostics are lost. Group E prints after the clear;
#   runtime failure lines go to the screen immediately and do not enter the startup-phase summary.
#
# [Injection] build_remote assembles 21 constants into PARAM_BLOCK at the head of Layer ②;
#   the 9 mirrored-function groups come from the single MIRROR_SRC, eval'd by Layer ① and inserted by Layer ② at build time.
#   No placeholders, no sed expressions, no dual string-replacement paths.
#
# [Privileges and commander process] Layer ① is the app-domain interactive side in the MT terminal (connect, menu, push,
#   warm-up display); Layer ② is started by `adb -s SERIAL shell sh procmon_remote.sh` and
#   is itself a uid=2000 shell-domain process. The external clock M, awk, tr, ps and all other
#   children are forked by Layer ② and inherit that privilege - no need to restart itself after connecting, and no need
#   to spawn a separate "commander process"; Layer ① must not become shell-domain or terminal interaction is lost.
#   M↔W communicates over two **plain-file mailboxes** CMD / ACK, without calling mknod or creating a FIFO:
#   /sdcard is FUSE and does not implement mknod, and some ROMs' SELinux even denies fifo_file:create in the shell
#   domain; the mailboxes only require a directory that can write regular files (verified by a real probe in D2),
#   and live under TMPD together with the double buffers, env, uidmap, STAT/WARN/DIED, with no extra permissions needed.
#
# [Device cleanup] Before each run (B0), clear leftover "unknown device" entries from the adb server;
#   clear again before entering brute-force and at the start of every brute-force round, before any port probe. Cleanup targets:
#   all ${IP}:port wireless entries (including offline / unauthorized / no permissions /
#   connecting / host / unknown states) + any entry whose state is not device; keep entries in state
#   device whose serial is not IP:port (emulator-5554 / USB serial), without harming normal direct-connect targets.
#   Actions = per-entry adb disconnect -> bare adb disconnect
#   (disconnect-all fallback) -> kill-server + start-server (clear half-open transports) -> re-read
#   devices to verify; if residue remains, mark B0 Degraded and note "not treated as usable ports".
#   The "unknown device" shown under system Settings -> Wireless debugging -> Paired devices is an adbd-side pairing
#   credential record; adb has no delete API for it, it does not appear in adb devices, and it does not take part in port brute-forcing, hence outside
#   this script's cleanup scope; the screen and docs state this honestly and do not claim it was cleared.
#
# [Idempotency] Repeating a unit must have the same side effects as running it once:
#   pure computation functions (`_trim` / `is_port` / `_strrep` / `_ck_diff`...) depend only on their inputs;
#   build substitutions (`_insert_block` mark consumed / `_build_param_block` /
#   `_engine_intact` resetting `_EI_OK` each time) are byte-identical on repeat; all file writes
#   are overwrites (engine / `procmon_env` / `uidmap` / `l1_anom` / `CLK_STAT`
#   and the CMD/ACK mailboxes use .tmp+mv atomic replacement; mailboxes dedup by monotonically increasing seq,
#   never append, never delete, and skip a re-read of old content); cleanup (`cleanup` /
#   `_clk_cleanup`) is reentrant.
#   Three easy break points are closed once more inside the functions, without relying on caller guards:
#   `_bp_stage_reader` keeps only one reader (otherwise orphans fight over fd3), `_clk_abort`
#   diagnoses only once (otherwise D11+why accumulates twice), `adb_purge_stale` prints its quiet=0
#   B0 card only once while cleanup still runs, and `_clear` returns immediately on signal reentry.
#   Accumulating types are by design, not defects: `_WARM_ANOM` / `_WARM_N` / `_F71` / `_round` /
#   `FAIL` / BRUTE rounds increment semantically; the main loop resets `_WARM_BOOT` each round to prevent cross-round
#   accumulation, and `_WARM_SHOWN` / `_E_SHOWN` / `_n20_sig` / WARN content comparison prevents
#   per-frame replay. Time sampling functions (`_ck_now` / `_now_ms`) advance with the clock and are explicitly excluded.
#
# [Handshake validation: mailbox + seq] The CMD mailbox is written only by M (GO seq=2n-1 / PAINTGO
#   seq=2n), the ACK mailbox only by W (ACK seq=3n-2 / READY seq=3n-1 /
#   DONE seq=3n). Every message is `seq TOKEN payload...`, written via .tmp+mv atomic replacement,
#   never deleted; the reader remembers the last processed seq and consumes only when seq is larger - the sole
#   defense against coalescing, frame mixing, and repeated release of "the file still holds the previous message".
#   All five messages validate the token, with checks distributed by direction (not three checks each):
#   M sends GO / PAINTGO; W receiving GO checks token + numeric emit/Tn/r̂, receiving PAINTGO checks token only;
#   W replies ACK / READY / DONE; M receiving ACK checks token + Tn frame number + numeric recv/Tn,
#   receiving READY checks token + numeric ready, receiving DONE checks token + matching recv frame number + numeric paint/recv
#   values.
#   Any mismatch or poll timeout (peer died abruptly) terminates immediately with the specific stage name (M writes .died,
#   W goes through _clk_abort -> rc=70); out-of-order, mixed-frame, or stale messages are never treated as a release signal.
#
# [Failure semantics] Handshake broken or mailbox poll timeout -> W-side _clk_abort diagnosis (including M's death cause
#   or the "no cause left" classification) + exit 70; clock preconditions (time source / fine-grained wait
#   / mailbox directory cannot write regular files) unmet -> D11 Failed (with probe path and errno)
#   + exit 71. Both are printed by main's back-edge as F1 "monitoring interrupted" per MON_RC, and are explicitly
#   excluded from C4's 1..127 "push channel failed, re-feed stdin" branch. rc=71 is a deterministic
#   environment failure; 2 consecutive occurrences stop auto-reconnect and print repair guidance instead of endlessly re-running warm-up;
#   a user signal HUP/INT/QUIT/TERM or MON_RC=0 -> the session ends and exits without another back-edge.
#   Other transient errors still sleep 1 and reconnect.
#
# [Real-device semantics / source build evidence] mksh R59 (2025/12/23) $(( )) is 32-bit signed,
#   $((0x7fffffff+1)) = -2147483648; one-true-awk's sprintf("%c",0) returns
#   an empty string (POSIX leaves it undefined), so NUL detection uses a length(NUL)==1 check plus a per-character scan fallback,
#   with \001 / \033 written as POSIX \ddd literals; toybox 0.8.15's tr does not expand
#   \ooo-\ooo escape ranges (verified on a real binary); SET1 lists all 32 bytes individually and SET2 is the same length.
#   Timing uses a small-range looping microsecond axis built by string trimming, avoiding 32-bit large-number overflow.
#
# [Display definitions] USER is recomputed every frame from Uid: in /proc/PID/status; the non-app uid->name
#   table lives in procmon_uidmap for reuse across frames and sessions (re-query ps/ls/passwd only for missing entries).
#   NAME takes the full cmdline arguments (control characters are normalized by toybox tr into printable characters
#   and then restored, not byte-for-byte verbatim); the main path does not truncate, NAME_MAX=3072 is only a degraded fallback, last column zero width.
#   CPU = Δ(utime+stime) / system total ticks difference dtk ×100; when dtk is unavailable fall back to
#   Δ/(CLK_TCK×dt)×100/NCPU; no clamp at 100, 2 decimal places. MEM = stat field 24
#   RSS × PAGESZ/1024 / MemTotal ×100, 2 decimal places; SCORE=(CPU+MEM)/2.
#   Red = CPU≥90 or MEM≥70 turns all fields of the row red; yellow = not red and a column's frame-over-frame change >70% turns only that column yellow.
#   Full command line > refresh period > every other optimization.
#
# [Maintenance contract] Changing Layer ②/③ behavior requires bumping ENGINE_VER (otherwise the resident engine keeps
#   reusing the old copy by version stamp); **comment text** inside the Layer ②/③ heredoc is also written into the persisted engine,
#   so comment corrections also require a version-stamp bump, otherwise the device still holds an old copy with old wording.
#   Changes to Layer ②'s _warm* mirrors must be synced in both copies; adding a placeholder requires both
#   an assignment line in _build_param_block and a Layer ② variable reference; adding/removing _warm_why
#   impact targets must be synced with the header's 32 declarations; device cleanup belongs only in Layer ①'s connection layer, and any added/changed call site
#   must cover all three places "startup B0 / brute-force entry / every brute-force round"; the self-monitoring script's
#   [READ] wording follows the display definitions. Any new function that prints status cards or writes shared state
#   must bring its own repeat-call guard or accumulation reset point (see [Idempotency]).
#   The current specification is in Current_Specification.md: §2 status card contract, §5 clock,
#   §8 device compatibility, §10 maintenance contract, §11 verification, §15 source build
#   evidence, Appendices A~E.
# ==========================================================================

IP="127.0.0.1"                # adb<->adbd on the same device uses loopback; only the port remains to be discovered
ANCHOR=""
HINT_PORT=34351
LAST_OK_PORT=""               # Port connected successfully during this run; kept in memory only, never persisted

case "$0" in
    */*) SELF_DIR=${0%/*} ;;
    *)   SELF_DIR=$PWD ;;
esac

# [Constants] Thresholds, target period, clock parameters, brute-force range and colors. ENGINE_VER is also the
#   version stamp of the resident engine (procmon_remote.sh / procmon_engine.awk); any change inside
#   REMOTE_EOF / AWK_EOF in the source (comments included) requires a bump, otherwise the persisted
#   files keep being reused by _engine_intact according to the version stamp.
#
# [Impact targets] Fixed at 32, matching every _warm_why call verbatim; none may be invented:
#   Connection / Auto-connect / Entering monitoring / Connection path / Brute-force speed / Manual input during sweep /
#   Shuffle randomness / Engine build / Engine location / Engine source / Push channel / Path representation /
#   Startup time / Snapshot location / Collection speed / Collected data / Scheduling priority / NAME completeness /
#   ADB location / This frame / This brute-force round / This monitoring round / This input / This choice /
#   This session / This pairing / This connection / Brute-force path / Clock time source / Sampling time source /
#   External module / Frame phase.
#   When adding/removing _warm_why entries, change this first, then sync the list in Current_Specification.md.
ENGINE_VER=82

# [Single source for mirrors] All 9 function groups are taken here by both Layers ①/②, spliced into Layer ② once at build time,
#   so the two copies cannot diverge structurally. Layer ① defines them via eval; Layer ② is inserted by build_remote.
MIRROR_SRC=$(cat <<'MIRROR_EOF'
_n20_run() {
    renice -n "$1" "$2" >/dev/null 2>&1 && return 0
    renice -n "$1" -p "$2" >/dev/null 2>&1
}
_n20_members() {
    _n20_pgid=$1
    _n20_list=
    _n20_hf=0
    case $- in *f*) _n20_hf=1; set +f ;; esac
    for _n20_pf in /proc/[0-9]*/stat; do
        _n20_pd=${_n20_pf%/stat}; _n20_pid=${_n20_pd##*/}
        IFS= read -r _n20_sl 2>/dev/null < "$_n20_pf" || continue
        set -- ${_n20_sl##*) }
        [ "$3" = "$_n20_pgid" ] || continue
        _n20_nice=${17}
        _n20_pol=${39}
        case "${_n20_nice#-}" in ''|*[!0-9]*) continue ;; esac
        case "$_n20_pol" in ''|*[!0-9]*) _n20_pol=0 ;; esac
        _n20_pol=$(( _n20_pol & 255 ))
        case "$_n20_pol" in 1|2|6)
            _n20_list="${_n20_list}R
"
            continue ;;
        esac
        _n20_list="${_n20_list}${_n20_pid} ${_n20_nice}
"
    done
    [ "$_n20_hf" -eq 1 ] && set -f
    return 0
}
_n20_apply() {
    _n20_tot=0; _n20_rt=0; _n20_bad=0; _n20_dead=0; _n20_gone=0; _n20_fixed=0
    while IFS= read -r _n20_l; do
        case "$_n20_l" in
            '') continue ;;
            R)  _n20_rt=$((_n20_rt + 1)); continue ;;
        esac
        set -- $_n20_l
        _n20_pid=$1; _n20_nice=$2
        _n20_tot=$((_n20_tot + 1))
        if ! IFS= read -r _n20_sl 2>/dev/null < "/proc/$_n20_pid/stat"; then
            _n20_dead=$((_n20_dead + 1)); continue
        fi
        set -- ${_n20_sl##*) }
        _n20_nice=${17}
        case "${_n20_nice#-}" in ''|*[!0-9]*) _n20_dead=$((_n20_dead + 1)); continue ;; esac
        [ "$_n20_nice" -eq -20 ] && continue
        _n20_k=0
        while [ "$_n20_k" -lt 3 ] && [ "$_n20_nice" -ne -20 ]; do
            _n20_k=$((_n20_k + 1))
            if [ "$_n20_k" -eq 1 ]; then
                _n20_inc=-20
            else
                _n20_inc=$(( -20 - _n20_nice ))
                [ "$_n20_inc" -lt -20 ] && _n20_inc=-20
            fi
            _n20_run "$_n20_inc" "$_n20_pid" || break
            if ! IFS= read -r _n20_sl 2>/dev/null < "/proc/$_n20_pid/stat"; then
                _n20_gone=1; break
            fi
            set -- ${_n20_sl##*) }
            _n20_nice=${17}
            case "${_n20_nice#-}" in ''|*[!0-9]*) break ;; esac
        done
        if [ "$_n20_gone" -eq 1 ]; then
            _n20_gone=0; _n20_dead=$((_n20_dead + 1)); continue
        fi
        if [ "$_n20_nice" -eq -20 ]; then
            _n20_fixed=$((_n20_fixed + 1))
        else
            _n20_bad=$((_n20_bad + 1))
        fi
    done <<EOF
$_n20_list
EOF
    return 0
}
_n20_scan() {
    if [ -z "${_n20_my:-}" ]; then
        _n20_my=""
        if IFS= read -r _n20_sl 2>/dev/null < /proc/$$/stat; then
            set -- ${_n20_sl##*) }
            _n20_my=$3
        fi
        case "${_n20_my#-}" in ''|*[!0-9]*) return 1 ;; esac
    fi
    _n20_members "$_n20_my" || return 1
    _n20_apply
    return 0
}
_nice20_group() {
    _n20_scan || return 1
    _n20_quiet=${1:-0}          # 1 = silent startup recheck, no duplicate printing
    if [ "$_n20_tot" -gt 0 ] && [ "$_n20_bad" -eq 0 ]; then
        if [ "$_n20_quiet" -eq 1 ]; then
            :
        elif [ "$_n20_dead" -gt 0 ]; then
            printf 'PROCMON priority: process group %s, all %s normal processes at NI -20 (skipped %s real-time; %s short-lived processes exited during scan, not counted)\n' \
                "$_n20_my" "$_n20_tot" "$_n20_rt" "$_n20_dead"
        else
            printf 'PROCMON priority: process group %s, all %s normal processes at NI -20 (skipped %s real-time)\n' \
                "$_n20_my" "$_n20_tot" "$_n20_rt"
        fi
    else
        if [ "$_n20_quiet" -eq 0 ]; then
            printf 'PROCMON priority: process group %s, %s/%s normal processes not at NI -20 (renice may be restricted; %s real-time skipped; %s short-lived processes exited during scan)\n' \
                "$_n20_my" "$_n20_bad" "$_n20_tot" "$_n20_rt" "$_n20_dead" >&2
        fi
    fi
    _n20_last_sig="${_n20_bad}/${_n20_fixed}/${_n20_dead}"
    return 0
}
_n20_tick() {
    _n20_scan || return 1
    _n20_sig="${_n20_bad}/${_n20_fixed}/${_n20_dead}"
    [ "$_n20_sig" = "${_n20_last_sig:-}" ] && return 0
    _n20_last_sig=$_n20_sig
    if [ "$_n20_bad" -eq 0 ] && [ "$_n20_fixed" -gt 0 ]; then
        printf 'PROCMON priority: process group %s, immediately pulled %s degraded processes back to -20 (skipped %s real-time)\n' \
            "$_n20_my" "$_n20_fixed" "$_n20_rt"
    elif [ "$_n20_bad" -gt 0 ]; then
        printf 'PROCMON priority: process group %s, %s processes still not at -20 (pulled back %s this round; renice may be restricted; %s short-lived processes exited during scan)\n' \
            "$_n20_my" "$_n20_bad" "$_n20_fixed" "$_n20_dead" >&2
    fi
    return 0
}
_warm()     {
    _w_line="  [$1] $2: $3  $4"
    case "$3" in
        OK) : ;;
        *)  # [Unit idempotency] Repeating the same non-OK card (already the last summary line) is not
            #   printed again, not appended to _WARM_ANOM, and does not increment _WARM_N. The main loop
            #   resets _WARM_ANOM each round, so the last-line check lapses without harming per-round cards.
            case "${_WARM_ANOM:-}" in
                *"$_w_line
") return 0 ;;
            esac ;;
    esac
    printf '  [%s] %s: %s  %s\n' "$1" "$2" "$3" "$4"
    case "$3" in
        OK) : ;;
        *)  _WARM_ANOM="${_WARM_ANOM:-}$_w_line
"
            _WARM_N=$(( ${_WARM_N:-0} + 1 )) ;;
    esac
}
_warm_why() {
    _ww_line="        └ [$1 | on $2: $3]"
    # [Unit idempotency] A why already at the end of the summary is neither printed nor appended again.
    # A new non-OK card replaces the last line, so the following why still prints normally.
    case "${_WARM_ANOM:-}" in
        *"$_ww_line
") return 0 ;;
    esac
    printf '%s\n' "$_ww_line"
    _WARM_ANOM="${_WARM_ANOM:-}$_ww_line
"
}
_warm_grp() { printf '%s\n' "--- $1 ---"; }
MIRROR_EOF
)
eval "$MIRROR_SRC"

INTERVAL=0.5                  # Target frame interval; the only implementation = M's T0+n×500000us absolute grid
EXT_CPU=90
EXT_MEM=70
WARN_CPU=50
WARN_MEM=30
REL_PCT=70
TOPN=20
NAME_MAX=3072
USER_W=18
ITV_US=500000
CLK_L0=5000
CLK_DEAD=3000
CLK_GUARD=4000
CLK_ABORT_RC=70
CLK_NOSRC_RC=71
CLK_JUMP_US=100000
CLK_LEAD_MIN=250000
CLK_LEAD_MAX=400000
CLK_LEAD_MARGIN=80000
MAX_FAIL_HINT=3
BRUTE_LO=30000
BRUTE_HI=49999
BRUTE_JOBS=${PROCMON_JOBS:-8}
case "$BRUTE_JOBS" in
    ''|*[!0-9]*|0) BRUTE_JOBS=8 ;;
esac
JOBS_AUTO=1
case "${PROCMON_JOBS+x}" in x) JOBS_AUTO=0 ;; esac
BRUTE_PIDS=""
BRUTE_READER_PID=""
_CR=$(printf '\r')

RED_PRI='\033[1;31m'
YEL_PRI='\033[1;33m'
GRN_PRI='\033[32m'
CYA_PRI='\033[36m'
RST_PRI='\033[0m'

SERIAL=""
FAIL=0
PAIRED=0                   # Valid long-term after one successful pairing

# Session-level cleanup: reclaims background jobs and temporary state, leaves the resident engine files alone.
cleanup() {
    if [ -n "$BRUTE_PIDS$BRUTE_READER_PID" ]; then
        kill $BRUTE_PIDS $BRUTE_READER_PID 2>/dev/null
        wait $BRUTE_PIDS $BRUTE_READER_PID 2>/dev/null
        BRUTE_PIDS=""; BRUTE_READER_PID=""
    fi
    { exec 3<&-; } 2>/dev/null
    rm -f /data/local/tmp/last_proc_stats.txt /data/local/tmp/curr_proc_stats.txt \
          "$SELF_DIR"/procmon_*.tmp "${ENGINE_DIR:-$SELF_DIR}"/procmon_*.tmp \
          /data/local/tmp/procmon_*.tmp "$SELF_DIR"/.procmon_probe* \
          "${ENGINE_DIR:-$SELF_DIR}"/.procmon_probe* \
          /data/local/tmp/.procmon_probe* 2>/dev/null
    return 0
}
_bye() { cleanup; exit 0; }
trap '_bye' INT TERM HUP QUIT
LOCAL_SNO=$(getprop ro.serialno 2>/dev/null)
_MY_UID=$(id -u 2>/dev/null)
case "$_MY_UID" in
    ''|*[!0-9]*) LOCAL_ID="$(id -un 2>/dev/null)@localhost" ;;
    *)
        if [ "$_MY_UID" -ge 10000 ]; then
            LOCAL_ID="u0_a$((_MY_UID - 10000))@localhost"
        else
            LOCAL_ID="$(id -un 2>/dev/null)@localhost"
        fi ;;
esac

ANCHOR="$LOCAL_ID"

# Pure parameter expansion trims leading/trailing whitespace; zero external commands.
_trim() {
    case $- in *f*) _tm_f=1 ;; *) _tm_f=0; set -f ;; esac
    set -- $1
    _tm_v="$*"
    _tm_v=${_tm_v%"$_CR"}
    printf '%s' "$_tm_v"
    [ "$_tm_f" -eq 0 ] && set +f
    return 0
}

# Probes timeout / awk / sed to decide which implementation path to use.
_tool_ok() {
    case "$1" in
        timeout) [ -n "$TIMEOUT_BIN" ] && "$TIMEOUT_BIN" 1 true >/dev/null 2>&1 ;;
        awk)     awk 'BEGIN{exit 0}' >/dev/null 2>&1 ;;
        sed)     printf 'x\n' | sed 's/x/y/' >/dev/null 2>&1 ;;
        *)       return 1 ;;
    esac
}

# Menu input parsing: clear first, then test [ -n ]; a valid last line without a newline must not be misread as EOF.
parse_menu() {
    MENU_PICK=""
    _p=$(_trim "$1")
    case "$_p" in
        1|2) MENU_PICK="$_p"; return 0 ;;
        *)   return 1 ;;
    esac
}

# Port validity check (1..65535, digits only).
is_port() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 5 ] || return 1
    case "$1" in 0*) return 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# Wireless debugging pairing code format check.
is_pair_code() {
        case "$1" in
        [0-9][0-9][0-9][0-9][0-9][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}


ADB=""                     # Final usable adb command; an absolute path is stored when available
ADB_BIN="${ADB_BIN:-}"     # Allows export ADB_BIN=/absolute/path before running
ADB_LAST=""
ADB_PROBE_LOG=""
ADB_DIAG=""                # noexec / missing_lib / missing; selects the self-check guidance
PRIV_CMD=""                # su -c / rish -c prefix for local direct sampling
MT_LIBS=""                 # MT dependency library directory actually in effect

HAS_TIMEOUT=0
TIMEOUT_BIN=$(command -v timeout 2>/dev/null) || TIMEOUT_BIN=""
if [ -n "$TIMEOUT_BIN" ]; then
    case "$TIMEOUT_BIN" in
        /*) [ -x "$TIMEOUT_BIN" ] || TIMEOUT_BIN="" ;;
    esac
    if [ -n "$TIMEOUT_BIN" ] && "$TIMEOUT_BIN" 1 true >/dev/null 2>&1; then
        HAS_TIMEOUT=1
    fi
fi

# Run with a timeout; devices without timeout degrade to direct execution so the whole block never hangs.
_tmo() {
    _tmo_n="$1"; shift
    [ -n "$ADB" ] || return 1
    shift                      # Drop the literal adb
    set -- "$ADB" "$@"
    if [ "$HAS_TIMEOUT" -eq 1 ]; then
        "$TIMEOUT_BIN" "$_tmo_n" "$@"
    else
        "$@"
    fi
}


# Verify a candidate adb is executable and --version works; distinguish missing libs / no exec bit / absent.
_adb_ok() {
    _ao_bin="$1"
    _ao_out=$("$_ao_bin" --version 2>&1)
    case "$_ao_out" in
        *'Android Debug Bridge'*) return 0 ;;
    esac
    ADB_PROBE_LOG="${ADB_PROBE_LOG}    ${_ao_bin} → ${_ao_out}\n"
    case "$_ao_out" in
        *'CANNOT LINK'*|*'.so'*'not found'*|*'needed by main executable'*)
            ADB_DIAG=missing_lib ;;
        *'Permission denied'*|*'error=13'*|*'not executable'*)
            [ "$ADB_DIAG" = missing_lib ] || ADB_DIAG=noexec ;;
        *)
            [ -n "$ADB_DIAG" ] || ADB_DIAG=missing ;;
    esac
    return 1
}

# Scans common MT directories for adb; patches LD_LIBRARY_PATH when dynamic libraries are missing.
_ra_scan() {
    _rs_path=$(command -v adb 2>/dev/null) || _rs_path=""
    case "$_rs_path" in /*) ;; *) _rs_path="" ;; esac
    for _rs_c in \
        "$ADB_BIN" \
        "$_rs_path" \
        "/data/user/0/bin.mt.plus/files/term/bin/adb" \
        "/data/user/0/bin.mt.plus.canary/files/term/bin/adb" \
        "/data/data/bin.mt.plus/files/term/bin/adb" \
        "/data/user/0/com.termux/files/usr/bin/adb" \
        "/data/data/com.termux/files/usr/bin/adb" \
        "/data/local/tmp/adb" \
        "/system/bin/adb" \
        "/system/xbin/adb"
    do
        [ -n "$_rs_c" ] || continue
        case "$_rs_c" in
            /*) [ -f "$_rs_c" ] || continue ;;
        esac
        case "$_rs_c" in
            /*) [ -x "$_rs_c" ] || chmod 755 "$_rs_c" 2>/dev/null ;;
        esac
        if _adb_ok "$_rs_c"; then
            ADB="$_rs_c"
            return 0
        fi
    done
    return 1
}

# Pins ADB to an absolute path; the ADB_BIN env var wins, probe log feeds A2/A4.
resolve_adb() {
    ADB=""
    ADB_PROBE_LOG=""
    ADB_DIAG=""
    ADB_FIXED=0

    MT_LIBS=""
    for _rl in \
        /data/user/0/bin.mt.plus/files/term/lib \
        /data/user/0/bin.mt.plus.canary/files/term/lib \
        /data/data/bin.mt.plus/files/term/lib \
        /data/user/0/com.termux/files/usr/lib \
        /data/data/com.termux/files/usr/lib
    do
        [ -d "$_rl" ] || continue
        _rl_has=0
        for _lh in "$_rl"/*.so "$_rl"/*.so.*; do
            [ -f "$_lh" ] && { _rl_has=1; break; }
        done
        [ "$_rl_has" -eq 1 ] || continue
        if [ -z "$MT_LIBS" ]; then MT_LIBS="$_rl"
        else MT_LIBS="$MT_LIBS:$_rl"; fi
    done

    if _ra_scan; then return 0; fi

    if [ "$ADB_DIAG" = missing_lib ] && [ -n "$MT_LIBS" ]; then
        LD_LIBRARY_PATH="${MT_LIBS}${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
        export LD_LIBRARY_PATH
        ADB_PROBE_LOG="${ADB_PROBE_LOG}    [auto-retry] LD_LIBRARY_PATH += ${MT_LIBS}\n"
        ADB_DIAG=""
        if _ra_scan; then ADB_FIXED=1; return 0; fi
    fi
    return 1
}

# Verify su / rish can obtain the shell(2000) identity and read /proc/1/stat.
_priv_ok() {
    _po_cmd="$1"
    if [ "$HAS_TIMEOUT" -eq 1 ]; then
        _po_uid=$("$TIMEOUT_BIN" 3 $_po_cmd 'id -u' </dev/null 2>/dev/null)
        case "$_po_uid" in ''|*[!0-9]*) return 1 ;; esac
        [ "$_po_uid" -eq 0 ] || [ "$_po_uid" -eq 2000 ] || return 1
        "$TIMEOUT_BIN" 3 $_po_cmd 'test -r /proc/1/stat' </dev/null 2>/dev/null || return 1
    else
        _po_uid=$($_po_cmd 'id -u' </dev/null 2>/dev/null)
        case "$_po_uid" in ''|*[!0-9]*) return 1 ;; esac
        [ "$_po_uid" -eq 0 ] || [ "$_po_uid" -eq 2000 ] || return 1
        $_po_cmd 'test -r /proc/1/stat' </dev/null 2>/dev/null || return 1
    fi
    return 0
}

# When wireless adb is unavailable, resolve the command prefix for local high-privilege direct sampling.
resolve_priv() {
    PRIV_CMD=""
    for _rp_c in "su -c" "rish -c"; do
        case "$_rp_c" in
            "su -c")   command -v su   >/dev/null 2>&1 || continue ;;
            "rish -c") command -v rish >/dev/null 2>&1 || continue ;;
        esac
        if _priv_ok "$_rp_c"; then
            PRIV_CMD="$_rp_c"
            return 0
        fi
    done
    return 1
}

ADB_LAST=""
# After connecting, verify device identity and shell availability to avoid connecting to the wrong device.
verify_target() {
    _vt_s="$1"
    [ -n "$_vt_s" ] || return 1
    _vt_probe=$(_tmo 6 adb -s "$_vt_s" shell 'printf PROCMON_OK' 2>/dev/null)
    case "$_vt_probe" in
        *PROCMON_OK*) ;;
        *)
            ADB_LAST="adb -s $_vt_s shell unresponsive (device offline / unauthorized?)"
            return 1 ;;
    esac
    if [ -n "$LOCAL_SNO" ]; then
        _vt_rs=$(_tmo 6 adb -s "$_vt_s" shell 'getprop ro.serialno' 2>/dev/null)
        [ -n "$_vt_rs" ] && _vt_rs=${_vt_rs%%[ 	]*}
        if [ -n "$_vt_rs" ] && [ "$_vt_rs" != "$LOCAL_SNO" ]; then
            printf "${YEL_PRI}PROCMON notice: serial differs from the locally registered value (remote=%s local=%s); connection is unaffected.${RST_PRI}\n" \
                "$_vt_rs" "$LOCAL_SNO" >&2
        fi
    fi
    SERIAL="$_vt_s"
    return 0
}

# Parse connect output: success / already connected / failure are three distinct semantics.
connect_says_ok() {
    case "$1" in
        *'connected to'*|*'Connected to'*|*'already connected'*|*'Already connected'*) return 0 ;;
        *) return 1 ;;
    esac
}

# Detect stale connections (present in the devices table but actually unusable).
adb_stale() {
    _tmo 4 adb devices 2>/dev/null | awk -v ip="$IP" '
        $1 ~ ("^" ip ":[0-9]+$") && NF >= 2 && $2 != "device" { bad = 1 }
        END { exit !bad }'
}
# kill-server + start-server self-heal, paired with settle_connect to wait for stability.
adb_heal() {
    [ -n "$ADB" ] || return 1
    _tmo 4 adb kill-server >/dev/null 2>&1 || return 1
    _tmo 6 adb start-server >/dev/null 2>&1 || return 1
    return 0
}

# [Device cleanup] Clear leftover "unknown device" entries from adb server before brute-forcing.
#   quiet=0 prints the B0 status card (startup group, with OK/Degraded/Failed + why); quiet=1 only prints
#   one progress line when entries were actually removed or still remain (sweep entry and every round), no screen spam when clean.
#   Returns 1 only when adb is unavailable or server reset fails; otherwise does its best and returns 0.
adb_purge_stale() {
    _pg_quiet=${1:-0}
    # [Idempotency] Within one process the quiet=0 B0 card prints only once; repeated calls still run the
    #   full cleanup (adb may have just recovered), only downgrading feedback to quiet progress, with no
    #   duplicate screen output and no second accumulation into _WARM_ANOM. quiet=1 per-round progress is unaffected.
    _pg_emit=$_pg_quiet
    if [ "$_pg_quiet" -eq 0 ]; then
        if [ "${_PG_B0_SHOWN:-0}" -eq 1 ]; then _pg_emit=1
        else _PG_B0_SHOWN=1; fi
    fi
    _pg_n=0
    _pg_left=0
    if [ -z "$ADB" ]; then
        if [ "$_pg_emit" -eq 0 ]; then
            _warm B0 'Device cleanup' Failed 'adb unavailable, cannot read the device table'
            _warm_why Limited 'Brute-force path' 'With no adb, local direct sampling or the menu is used; the sweep never starts and no stale transport can interfere'
        fi
        return 1
    fi
    _pg_list=$(_tmo 6 adb devices 2>/dev/null | awk -v ip="$IP" '
        /^List/ || /^\*/ || /^[ \t]*$/ { next }
        {
            line = $0
            p = index(line, "\t")
            if (p) { s = substr(line, 1, p-1); r = substr(line, p+1) }
            else { s = line; sub(/[ \t].*$/, "", s); r = substr(line, length(s)+1) }
            if (s == "") next
            st = r; sub(/[ \t].*$/, "", st)
            # Keep valid devices in state device whose serial is not IP:port; list everything else for cleanup
            if (st == "device" && s !~ ("^" ip ":[0-9]+$")) next
            print s
        }')
    while IFS= read -r _pg_s; do
        [ -n "$_pg_s" ] || continue
        _tmo 4 adb disconnect "$_pg_s" >/dev/null 2>&1
        _pg_n=$((_pg_n + 1))
    done <<EOF
$_pg_list
EOF
    # Bare disconnect is the disconnect-all fallback; some stripped-down adb builds lack it, so ignore its rc
    _tmo 4 adb disconnect >/dev/null 2>&1
    if ! adb_heal; then
        if [ "$_pg_emit" -eq 0 ]; then
            _warm B0 'Device cleanup' Failed "adb server reset failed ($_pg_n entries disconnected)"
            _warm_why Limited 'Brute-force path' 'server not ready; cleanup is still retried every sweep round, and the full port-table probe does not depend on leftover devices entries'
        else
            printf 'PROCMON pre-sweep device cleanup: adb server reset failed (%s entries disconnected)\n' "$_pg_n" >&2
        fi
        return 1
    fi
    _pg_left=$(_tmo 6 adb devices 2>/dev/null | awk -v ip="$IP" '
        /^List/ || /^\*/ || /^[ \t]*$/ { next }
        {
            line = $0
            p = index(line, "\t")
            if (p) { s = substr(line, 1, p-1); r = substr(line, p+1) }
            else { s = line; sub(/[ \t].*$/, "", s); r = substr(line, length(s)+1) }
            if (s == "") next
            st = r; sub(/[ \t].*$/, "", st)
            if (st == "device" && s !~ ("^" ip ":[0-9]+$")) next
            n++
        }
        END { print n+0 }')
    if [ "$_pg_left" -eq 0 ]; then
        if [ "$_pg_emit" -eq 0 ]; then
            _warm B0 'Device cleanup' OK \
                "Disconnected $_pg_n stale entries; adb devices is clean (valid non-wireless devices kept; UI pairing records not included)"
        else
            [ "$_pg_n" -gt 0 ] && \
                printf 'PROCMON pre-sweep device cleanup: disconnected %s stale entries, device table clean\n' "$_pg_n"
        fi
    else
        if [ "$_pg_emit" -eq 0 ]; then
            _warm B0 'Device cleanup' Degraded "After disconnecting $_pg_n, $_pg_left stale entries remain"
            _warm_why Limited 'Brute-force path' 'Stale entries do not enter the usable-port set of ports_from_devices; the sweep probes the full loopback port table and does not treat them as connected devices'
        else
            printf 'PROCMON pre-sweep device cleanup: after disconnecting %s, %s stale entries remain (excluded from the port table)\n' \
                "$_pg_n" "$_pg_left"
        fi
    fi
    return 0
}
# Brief wait after connecting, so the engine is not pushed the instant the link comes up.
settle_connect() {
    _sc_p="$1"; _sc_raw="$2"; _sc_quiet=${3:-0}
    ADB_LAST="$_sc_raw"
    if ! connect_says_ok "$_sc_raw"; then
        [ "$_sc_quiet" -eq 1 ] || \
            printf 'PROCMON port %s: adb connect raw output "%s"\n' "$_sc_p" "$_sc_raw"
        return 1
    fi
    _sc_try=0
    _sc_reason=""
    while [ "$_sc_try" -lt 3 ]; do
        _sc_try=$((_sc_try + 1))
        if verify_target "${IP}:${_sc_p}"; then
            printf "${GRN_PRI}PROCMON port %s connected | actual serial %s${RST_PRI}\n" \
                "$_sc_p" "${IP}:${_sc_p}"
            return 0
        fi
        _sc_reason="$ADB_LAST"
        _sc_devs=$(ports_from_devices)
        while IFS= read -r _sc_s; do
            [ -n "$_sc_s" ] || continue
            [ "$_sc_s" = "${IP}:${_sc_p}" ] && continue
            if verify_target "$_sc_s"; then
                printf "${GRN_PRI}PROCMON port %s connected | actual serial %s${RST_PRI}\n" \
                    "$_sc_p" "$_sc_s"
                return 0
            fi
            _sc_reason="$ADB_LAST"
        done <<EOF
$_sc_devs
EOF
        [ "$_sc_try" -lt 3 ] && sleep 1 2>/dev/null
        if [ "$_sc_try" -eq 1 ] && adb_stale; then
            if ! adb_heal; then
                printf "${YEL_PRI}PROCMON port %s: adb server reset failed (kill/start-server error)${RST_PRI}\n" \
                    "$_sc_p"
                return 1
            fi
            _sc_raw=$(_tmo 8 adb connect "${IP}:${_sc_p}" 2>&1)
            ADB_LAST="$_sc_raw"
            if ! connect_says_ok "$_sc_raw"; then
                if [ "$_sc_quiet" -eq 1 ]; then
                    printf 'PROCMON port %s: reconnect after reset failed (%s)\n' \
                        "$_sc_p" "$_sc_raw"
                else
                    printf "${YEL_PRI}PROCMON port %s reconnect after reset failed: %s${RST_PRI}\n" \
                        "$_sc_p" "$_sc_raw"
                fi
                return 1
            fi
        fi
    done
    if [ "$_sc_quiet" -eq 1 ]; then
        printf 'PROCMON port %s: connect succeeded but device unusable (%s)\n' "$_sc_p" "$_sc_reason"
        return 1
    fi
    printf "${YEL_PRI}PROCMON port %s connection diagnostic: connect succeeded, device validation failed${RST_PRI}\n" "$_sc_p"
    printf '    adb connect raw output : %s\n' "$_sc_raw"
    printf '    Serials tried          : %s and all device entries in the table\n' "${IP}:${_sc_p}"
    printf '    Last failure reason    : %s\n' "$_sc_reason"
    printf '    adb devices      :\n'
    _tmo 6 adb devices 2>&1 | while IFS= read -r _sc_l; do printf '      %s\n' "$_sc_l"; done
    printf '    Hint: unauthorized -> tap "Allow wireless debugging" on the device; offline -> toggle wireless debugging off and on\n'
    return 1
}

# Port source 1: host:port from adb devices.
ports_from_devices() {
    _tmo 6 adb devices 2>/dev/null | awk -v ip="$IP" '
        $1 == "List" || $1 == "" { next }
        {
            ok = 0
            for (i = 2; i <= NF; i++) if ($i == "device") { ok = 1; break }
            if (!ok) next
            line = $0
            di = index(line, "\tdevice")
            if (di == 0) {
                if (match(line, / device([ \t]|$)/)) di = RSTART
            }
            if (di == 0) next
            _st = substr(line, di + 1)
            if (substr(_st, 1, 6) != "device") next
            _ch = substr(_st, 7, 1)
            if (_ch != "" && _ch != " " && _ch != "\t") next
            serial = substr(line, 1, di - 1)
            sub(/[ \t]+$/, "", serial)
            if (serial == "") next
            if (serial ~ ("^" ip ":[0-9]+$")) first[++n1] = serial
            else                             second[++n2] = serial
        }
        END { for (i=1;i<=n1;i++) print first[i]; for (i=1;i<=n2;i++) print second[i] }'
}

# Port source 2: adb mdns services.
ports_from_mdns() {
    _tmo 4 adb mdns services 2>/dev/null | awk -v ip="$IP" '
        function emit(p) {
            if (p ~ /^[0-9]+$/ && p > 1024 && p < 65536 && !seen[p]++) out[++oc] = p
        }
        {
            if ($0 ~ /_adb-tls-connect/) {
                n = split($0, f, /[ \t]+/)
                for (i=1; i<=n; i++)
                    if (f[i] ~ "^" ip ":[0-9]+$") { split(f[i], q, ":"); emit(q[2]) }
            }
            if ($0 ~ /^ipv4:/) { cur = $0; gsub(/[^0-9.]/, "", cur) }
            if ($0 ~ /^port:/) { p = $0; gsub(/[^0-9]/, "", p); if (cur == ip) emit(p) }
        }
        END { for (i=1;i<=oc;i++) print out[i] }
    '
}

# Port source 3: wireless debugging port from system properties.
ports_from_props() {
    getprop 2>/dev/null | awk -F'[][]' '
        /port/ && /adb|tls/ {
            key=$2; val=$4
            if (val ~ /^[0-9]+$/ && val > 1024 && val < 65536 &&
                key !~ /pair/ && !seen[val]++) print val
        }'
}

# Port source 4: listening ports from /proc/net/tcp.
ports_from_listen() {
    awk '
        function h2d(h,   i,c,v,n) {
            n=0
            for (i=1; i<=length(h); i++) {
                c=toupper(substr(h,i,1)); v=index("0123456789ABCDEF",c)-1
                n=n*16+v
            }
            return n
        }
        $4 == "0A" {
            split($2, a, ":"); p=h2d(a[2])
            if (p > 1024 && p < 65536 && !seen[p]++) print p
        }
    ' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

# Single-port connect + validation; on success record LAST_OK_PORT for priority reuse next time.
try_port() {
    _tp_p="$1"
    is_port "$_tp_p" || return 1
    ADB_LAST=$(_tmo 8 adb connect "${IP}:${_tp_p}" 2>&1)
    case "$ADB_LAST" in
        *'connected to'*|*'Connected to'*|*'already connected'*|*'Already connected'*) ;;
        *)
            printf "${RED_PRI}adb connect %s:%s → %s${RST_PRI}\n" "$IP" "$_tp_p" "$ADB_LAST"
            return 1 ;;
    esac
    case "$ADB_LAST" in
        *'already connected'*|*'Already connected'*) ;;
        *) sleep 1 ;;
    esac
    if settle_connect "$_tp_p" "$ADB_LAST" 1; then
        LAST_OK_PORT="$_tp_p"      # Tried first on the next auto-reconnect
        return 0
    fi
    show_adb_state
    return 1
}

# Print the current connection diagnostic to the startup screen.
show_adb_state() {
    printf "${YEL_PRI}--- adb devices ---${RST_PRI}\n"
    _tmo 6 adb devices 2>&1 | while IFS= read -r _sa_l; do
        printf '    %s\n' "$_sa_l"
    done
    printf "${YEL_PRI}--- Last adb output ---${RST_PRI}\n"
    printf '    %s\n' "$ADB_LAST"
}

# Auto-reconnect: reuse the last successful port first, then probe the candidate list one by one.
try_reconnect() {
    _tr_verbose=${1:-0}
    [ -n "$ADB" ] || return 1

    _tr_devs=$(ports_from_devices)
    _tr_direct=""
    while IFS= read -r _tr_s; do
        [ -n "$_tr_s" ] || continue
        if verify_target "$_tr_s"; then _tr_direct="$_tr_s"; break; fi
    done <<EOF
$_tr_devs
EOF
    if [ -n "$_tr_direct" ]; then
        [ "$_tr_verbose" -eq 1 ] && \
            printf "${GRN_PRI}PROCMON connected directly to %s${RST_PRI}\n" "$_tr_direct"
        return 0
    fi

    [ "$_tr_verbose" -eq 1 ] && \
        printf 'PROCMON not connected directly, trying %s:%s ...\n' "$IP" "$HINT_PORT"
    _tr_prev=""
    _tr_hint_ok=""
    for _tr_p in "$LAST_OK_PORT" "$HINT_PORT"; do
        [ -n "$_tr_p" ] || continue
        [ "$_tr_p" = "$_tr_prev" ] && continue
        _tr_prev="$_tr_p"
        if try_port "$_tr_p" >/dev/null 2>&1; then _tr_hint_ok="$_tr_p"; break; fi
    done
    if [ -n "$_tr_hint_ok" ]; then
        [ "$_tr_verbose" -eq 1 ] && \
            printf "${GRN_PRI}PROCMON %s:%s direct connect succeeded${RST_PRI}\n" "$IP" "$_tr_hint_ok"
        return 0
    fi
    [ "$_tr_verbose" -eq 1 ] && \
        printf "${YEL_PRI}PROCMON %s:%s unreachable, continuing other auto-discovery...${RST_PRI}\n" \
            "$IP" "$HINT_PORT"

    _tr_c=""
    while IFS= read -r _tr_s; do
        case "$_tr_s" in
            "${IP}:"*) if try_port "${_tr_s#*:}"; then _tr_c=1; break; fi ;;
        esac
    done <<EOF
$_tr_devs
EOF
    [ -n "$_tr_c" ] && return 0

    for _tr_p in $(ports_from_mdns); do
        try_port "$_tr_p" && return 0
    done
    for _tr_p in $(ports_from_props); do
        try_port "$_tr_p" && return 0
    done
    for _tr_p in $(ports_from_listen); do
        try_port "$_tr_p" && return 0
    done
    return 1
}

# Manual pairing; after one success PAIRED stays valid long-term and the menu no longer consumes pairing codes.
do_pair() {
    _dp_port="$1"; _dp_code="$2"
    _dp_out=$(printf '%s\n' "$_dp_code" | \
              _tmo 12 adb pair "${IP}:${_dp_port}" "$_dp_code" 2>&1)
    case "$_dp_out" in
        *'uccessfully paired'*|*'UCCESSFULLY PAIRED'*) ;;
        *)
            _dp_out=$(printf '%s\n' "$_dp_code" | \
                      _tmo 12 adb pair "${IP}:${_dp_port}" 2>&1) ;;
    esac
    case "$_dp_out" in
        *'uccessfully paired'*|*'UCCESSFULLY PAIRED'*) ;;
        *)
            [ -n "$_dp_out" ] || _dp_out="adb not executed (binary unavailable or call skipped)"
            printf "${RED_PRI}Pairing failed: %s${RST_PRI}\n" "$_dp_out"
            ADB_LAST="$_dp_out"
            return 1 ;;
    esac
    printf "${GRN_PRI}Pairing succeeded, waiting for adb to reconnect automatically...${RST_PRI}\n"
    PAIRED=1
    sleep 1
    if try_reconnect; then return 0; fi
    ADB_LAST="Pairing completed, but local auto-discovery (mDNS / properties / listening ports) found no connection port"
    printf "${YEL_PRI}%s${RST_PRI}\n" "$ADB_LAST"
    return 2
}

# Millisecond clock for menu brute-force: string trimming avoids mksh 32-bit large-number overflow.
_now_ms() {
    _nm=$(date +%s%N 2>/dev/null)
    case "$_nm" in
        ''|*[!0-9]*)
            _nm=$(date +%s 2>/dev/null)
            case "$_nm" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
            _nm=${_nm#??????}          # low 4 digits of seconds
            printf '%s000' "$_nm" ;;   # milliseconds always 0, unit still ms
        *)
            _sec=${_nm%?????????}      # leading part = seconds
            _ns=${_nm#$_sec}           # last 9 digits = nanoseconds
            _ms=${_ns%??????}          # first 3 digits = milliseconds
            _lo=${_sec#??????}         # low 4 digits of seconds
            printf '%s%s' "$_lo" "$_ms" ;;
    esac
}

# [NI recheck] Layers ① and ② each hold a byte-identical implementation: set NI=-20 only for normal
#   processes in this process group, skip real-time scheduled ones; recheck every round, stay silent while the status signature is unchanged.

# Enumerate normal processes in this process group; skip real-time scheduled processes.

# Fork renice for processes not at target, recording success / failure / exited-during-scan counts.

# Scan current NI state, producing bad / fixed / dead / rt / tot.

# Run one priority recheck on this process group at startup.

# Recheck every round: silent while the signature is unchanged, pull back immediately on degradation and report.

# Port brute-force: read user input independently, without blocking the scan workers.
_bp_stage_reader() {
    # [Idempotency] Only one reader is allowed per brute-force session. Repeat calls return immediately, otherwise a
    #   second background reader is forked, overwriting BRUTE_READER_PID and orphaning the first,
    #   and both processes share the same open file description on fd3, stealing each other's input lines.
    #   On a hit or exit the caller clears BRUTE_READER_PID, allowing a rebuild next time.
    if [ -n "${BRUTE_READER_PID:-}" ]; then
        if kill -0 "$BRUTE_READER_PID" 2>/dev/null; then return 0; fi
        wait "$BRUTE_READER_PID" 2>/dev/null
        BRUTE_READER_PID=""
    fi
    if ( exec 3<&0 ) 2>/dev/null; then
        exec 3<&0
    else
        exec 3</dev/null
        printf "${YEL_PRI}PROCMON notice: stdin unreadable, the port input box is disabled during sweep (automatic sweep unaffected)${RST_PRI}\n" >&2
        _warm B3 'Brute-force channel' Degraded 'stdin unreadable, port input box disabled'
        _warm_why Limited 'Manual input during sweep' 'The automatic sweep still covers everything; only manual port insertion is unavailable'
    fi
    ( trap - 0 1 2 15
      while IFS= read -r _bp_l; do
          _bp_up=$(_trim "$_bp_l")
          if is_port "$_bp_up"; then
              printf 'PROCMON received port %s, stopping the sweep and connecting...\n' "$_bp_up"
              printf '%s\n' "$_bp_up" >> "$_bp_inf"
              printf '1' > "$_bp_stopf"
          else
              printf 'PROCMON ignoring non-port input "%s", continuing the sweep\n' "$_bp_up"
          fi
      done ) <&3 3<&- &
    BRUTE_READER_PID=$!
}

# Port brute-force: pure-shell shuffle and sharding (no shuf, zero omissions, zero duplicates).
_bp_stage_shuffle() {
        # [Unit idempotency] Seed is cached per round: repeating the same round reuses the same seed,
        #   so date +%s crossing a second boundary does not reshuffle into a different order; recompute only on a new round, randomness unchanged.
        if [ "${_BP_SEED_ROUND:-}" != "$_bp_round" ]; then
            _bp_t=$(date +%s 2>/dev/null) || _bp_t=0
            case "$_bp_t" in ''|*[!0-9]*) _bp_t=0 ;; esac
            _BP_SEED_ROUND=$_bp_round
            _BP_SEED=$(( (_bp_t % 1000000) + $$ + (_bp_round % 10000) * 7919 ))
        fi
        _bp_seed=$_BP_SEED
        _bp_step=$(( _bp_total / BRUTE_JOBS / 6 ))
        [ "$_bp_step" -lt 25 ] && _bp_step=25

        _bp_j=1
        while [ "$_bp_j" -le "$BRUTE_JOBS" ]; do
            : > "$_bp_dir/procmon_b$_bp_j.tmp"
            _bp_j=$((_bp_j + 1))
        done
        _bp_shuffled=0
        if _tool_ok awk; then
            awk -v lo="$BRUTE_LO" -v hi="$BRUTE_HI" -v seed="$_bp_seed" \
                -v jobs="$BRUTE_JOBS" -v dir="$_bp_dir" 'BEGIN {
                srand(seed)
                n = hi - lo + 1
                for (i = 0; i < n; i++) a[i] = lo + i
                for (i = n - 1; i > 0; i--) {
                    j = int(rand() * (i + 1))
                    t = a[i]; a[i] = a[j]; a[j] = t
                }
                for (i = 0; i < n; i++) {
                    k = i % jobs + 1
                    print a[i] > (dir "/procmon_b" k ".tmp")
                }
                for (k = 1; k <= jobs; k++) close(dir "/procmon_b" k ".tmp")
            }' 2>/dev/null && _bp_shuffled=1
        fi
        if [ "$_bp_shuffled" -ne 1 ]; then
            _bp_j=1
            while [ "$_bp_j" -le "$BRUTE_JOBS" ]; do
                : > "$_bp_dir/procmon_b$_bp_j.tmp"
                _bp_q=$(( BRUTE_LO + _bp_j - 1 ))
                while [ "$_bp_q" -le "$BRUTE_HI" ]; do
                    printf '%s\n' "$_bp_q" >> "$_bp_dir/procmon_b$_bp_j.tmp"
                    _bp_q=$((_bp_q + BRUTE_JOBS))
                done
                _bp_j=$((_bp_j + 1))
            done
        fi
}

# Port brute-force: generate the 30000~49999 candidate set.
_bp_stage_candidates() {
        _bp_cand=$(ports_from_props 2>/dev/null)
        [ -n "$LAST_OK_PORT" ] && _bp_cand="$LAST_OK_PORT
$_bp_cand"
        _bp_ec=0
        if [ -n "$_bp_cand" ]; then
            while IFS= read -r _bp_ep; do
                [ "$_bp_ec" -ge 8 ] && break
                _bp_ep=$(_trim "$_bp_ep")
                is_port "$_bp_ep" || continue
                _bp_ec=$((_bp_ec + 1))
                _bp_eo=$(_tmo 3 adb connect "${IP}:${_bp_ep}" 2>&1)
                if connect_says_ok "$_bp_eo"; then
                    printf '%s\n' "$_bp_ep" >> "$_bp_hitf"
                    break
                fi
            done <<EOF
$_bp_cand
EOF
        fi
}

# Port brute-force: concurrent connect, concurrency controlled by BRUTE_JOBS / JOBS_AUTO.
_bp_stage_workers() {
        if [ ! -s "$_bp_hitf" ] && [ ! -f "$_bp_stopf" ]; then
            BRUTE_PIDS=""
            _bp_t0=$(_now_ms)
            _bp_j=1
            while [ "$_bp_j" -le "$BRUTE_JOBS" ]; do
                (
                    trap - 0 1 2 15
                    _w_j=$_bp_j
                    _w_list="$_bp_dir/procmon_b$_w_j.tmp"
                    _w_cnt="$_bp_dir/procmon_c$_w_j.tmp"
                    _w_hit="$_bp_hitf"
                    _w_stop="$_bp_stopf"
                    _w_n=0
                    _w_t0=$(date +%s 2>/dev/null) || _w_t0=0
                    while IFS= read -r _w_p; do
                        [ -n "$_w_p" ] || continue
                        _w_n=$((_w_n + 1))
                        if [ "$HAS_TIMEOUT" -eq 1 ]; then
                            _w_o=$("$TIMEOUT_BIN" 3 "$ADB" connect "${IP}:${_w_p}" 2>&1)
                            [ "$?" -ge 124 ] && break
                        else
                            _w_o=$("$ADB" connect "${IP}:${_w_p}" 2>&1)
                        fi
                        if connect_says_ok "$_w_o"; then
                            printf '%s\n' "$_w_p" >> "$_w_hit"
                            break
                        fi
                        if [ $((_w_n % 10)) -eq 0 ]; then
                            { [ -s "$_w_hit" ] || [ -f "$_w_stop" ]; } && break
                            kill -0 $$ 2>/dev/null || break
                            _w_t1=$(date +%s 2>/dev/null) || _w_t1=0
                            if [ "$_w_t0" -gt 0 ] && [ "$_w_t1" -gt 0 ] && \
                               [ $((_w_t1 - _w_t0)) -ge 3 ]; then break; fi
                            _w_t0=$_w_t1
                        fi
                        if [ "$_w_j" -eq 1 ] && [ $((_w_n % _bp_step)) -eq 0 ]; then
                            printf 'PROCMON sweep round %s, %s workers running (shard 1 tried %s)\n' \
                                "$_bp_round" "$BRUTE_JOBS" "$_w_n"
                        fi
                    done < "$_w_list"
                    printf '%s\n' "$_w_n" > "$_w_cnt"
                ) 3<&- </dev/null &
                BRUTE_PIDS="$BRUTE_PIDS $!"
                _bp_j=$((_bp_j + 1))
            done
            wait $BRUTE_PIDS 2>/dev/null
            _bp_t1=$(_now_ms)
            BRUTE_PIDS=""
        fi
}

# Port brute-force: aggregate hits and failure counts.
_bp_stage_counts() {
        _bp_sum=0
        _bp_j=1
        while [ "$_bp_j" -le "$BRUTE_JOBS" ]; do
            if [ -s "$_bp_dir/procmon_c$_bp_j.tmp" ]; then
                IFS= read -r _bp_cv 2>/dev/null < "$_bp_dir/procmon_c$_bp_j.tmp"
                case "$_bp_cv" in ''|*[!0-9]*) ;; *) _bp_sum=$((_bp_sum + _bp_cv)) ;; esac
            fi
            _bp_j=$((_bp_j + 1))
        done
}

# Port brute-force: wait for workers to converge and reap them.
_bp_stage_settle() {
        _bp_hit=""
        if [ -s "$_bp_inf" ]; then
            _bp_cur=0
            while IFS= read -r _bp_ul; do
                _bp_cur=$((_bp_cur + 1))
                [ "$_bp_cur" -le "$_bp_ufseen" ] && continue
                _bp_ufseen=$_bp_cur
                is_port "$_bp_ul" || continue
                _bp_uo=$("$ADB" connect "${IP}:${_bp_ul}" 2>&1)
                if settle_connect "$_bp_ul" "$_bp_uo"; then
                    _bp_hit="$_bp_ul"
                    break
                fi
                printf 'PROCMON port %s unreachable, continuing the sweep\n' "$_bp_ul"
            done < "$_bp_inf"
        fi
        rm -f "$_bp_stopf" 2>/dev/null
        if [ -z "$_bp_hit" ] && [ -s "$_bp_hitf" ]; then
            while IFS= read -r _bp_hp; do
                is_port "$_bp_hp" || continue
                if settle_connect "$_bp_hp" "connected to ${IP}:${_bp_hp}"; then
                    _bp_hit="$_bp_hp"
                    break
                fi
            done < "$_bp_hitf"
        fi
}

# Port brute-force: dynamically tune concurrency and batch size by hit rate.
_bp_stage_tune() {
        printf 'PROCMON round %s tried %s/%s ports with no hit, reshuffling and continuing (device table cleared, server reset, Ctrl+C to exit)\n' \
            "$_bp_round" "$_bp_sum" "$_bp_total"
        if [ "$JOBS_AUTO" -eq 1 ] && [ "$_bp_t1" -gt "$_bp_t0" ] && \
           [ "$_bp_sum" -gt 0 ]; then
            _bp_el=$((_bp_t1 - _bp_t0))
            _bp_tp=$(( _bp_sum * 1000 / _bp_el ))
            if [ "$_bp_probe_j" -eq 0 ]; then
                if [ "$_bp_best_r" -eq 0 ]; then _bp_best_r=$_bp_tp
                else _bp_best_r=$(( (_bp_best_r + _bp_tp) / 2 )); fi
                if [ "$_bp_hold" -gt 0 ]; then
                    _bp_hold=$((_bp_hold - 1))
                else
                    _bp_nj=$(( _bp_best_j + _bp_sdir ))
                    if [ "$_bp_nj" -lt 1 ] || [ "$_bp_nj" -gt "$_bp_total" ]; then
                        _bp_sdir=$(( -_bp_sdir ))
                    else
                        _bp_probe_j=$_bp_nj; _bp_probe_r=0; _bp_probe_n=0
                        BRUTE_JOBS=$_bp_nj
                        printf 'PROCMON concurrent probe %s workers (baseline %s ports/s)\n' \
                            "$BRUTE_JOBS" "$_bp_best_r"
                    fi
                fi
            else
                if [ "$_bp_probe_r" -eq 0 ]; then _bp_probe_r=$_bp_tp
                else _bp_probe_r=$(( (_bp_probe_r + _bp_tp) / 2 )); fi
                _bp_probe_n=$((_bp_probe_n + 1))
                if [ "$_bp_probe_n" -ge 2 ]; then
                    _bp_gain=$(( _bp_probe_r - _bp_best_r ))
                    _bp_dead=$(( _bp_best_r / 20 ))
                    if [ "$_bp_gain" -gt "$_bp_dead" ]; then
                        _bp_old=$_bp_best_j
                        _bp_best_j=$_bp_probe_j; _bp_best_r=$_bp_probe_r; _bp_fails=0
                        _bp_conv=0
                        _bp_nj=$(( _bp_best_j + _bp_sdir ))
                        if [ "$_bp_nj" -lt 1 ] || [ "$_bp_nj" -gt "$_bp_total" ]; then
                            _bp_probe_j=0; BRUTE_JOBS=$_bp_best_j; _bp_hold=10
                        else
                            _bp_probe_j=$_bp_nj; BRUTE_JOBS=$_bp_nj
                            _bp_probe_r=0; _bp_probe_n=0
                        fi
                        printf 'PROCMON concurrency %s->%s workers (measured %s ports/s, gain >5%%)\n' \
                            "$_bp_old" "$_bp_best_j" "$_bp_best_r"
                    else
                        BRUTE_JOBS=$_bp_best_j
                        _bp_probe_j=0; _bp_probe_r=0; _bp_probe_n=0
                        if [ "$_bp_conv" -eq 1 ]; then
                            _bp_hold=10
                            printf 'PROCMON concurrency back to %s workers (no measured gain; holding convergence)\n' "$BRUTE_JOBS"
                        else
                            _bp_fails=$((_bp_fails + 1))
                            _bp_sdir=$(( -_bp_sdir ))
                            if [ "$_bp_fails" -ge 2 ]; then
                                _bp_hold=10; _bp_fails=0; _bp_conv=1; _bp_sdir=1
                            fi
                            printf 'PROCMON concurrency back to %s workers (no measured gain; reversing direction)\n' "$BRUTE_JOBS"
                        fi
                    fi
                fi
            fi
        fi
}
# Port brute-force main flow: shard -> concurrent probe -> user input can stop at any time -> return on hit.
brute_ports() {
    _bp_total=$(( BRUTE_HI - BRUTE_LO + 1 ))
    _bp_dir=""
    for _bp_d in "$SELF_DIR" /data/local/tmp; do
        [ -d "$_bp_d" ] || continue
        _bp_probe="$_bp_d/.procmon_probe.$$"
        ( : > "$_bp_probe" ) 2>/dev/null || continue
        rm -f "$_bp_probe" 2>/dev/null
        _bp_dir="$_bp_d"
        break
    done
    [ -n "$_bp_dir" ] || return 1
    _bp_hitf="$_bp_dir/procmon_hit.tmp"     # Port hit by a worker
    _bp_inf="$_bp_dir/procmon_in.tmp"       # User input queue, kept across rounds
    _bp_stopf="$_bp_dir/procmon_stop.tmp"   # Stop signal set when user input arrives
    _bp_ufseen=0
    _bp_best_j=$BRUTE_JOBS; _bp_best_r=0
    _bp_probe_j=0; _bp_probe_r=0; _bp_probe_n=0
    _bp_sdir=1; _bp_hold=0; _bp_fails=0; _bp_conv=0
    rm -f "$_bp_hitf" "$_bp_inf" "$_bp_stopf" \
          "$_bp_dir"/procmon_b*.tmp "$_bp_dir"/procmon_c*.tmp 2>/dev/null

    printf "${YEL_PRI}PROCMON option 1 -> %s:%s-%s randomized concurrent sweep (%s workers to start, adapted to measured throughput, stop on hit)${RST_PRI}\n" \
        "$IP" "$BRUTE_LO" "$BRUTE_HI" "$BRUTE_JOBS"
    printf "${YEL_PRI}During the sweep you can type a port and press Enter for immediate priority (Ctrl+C to exit)${RST_PRI}\n"
    # [Before entering brute-force each time] Clean up first, then start reader / workers
    adb_purge_stale 1
    _warm B3 'Brute-force channel' OK "Dir $_bp_dir writable / $BRUTE_JOBS workers adaptive / device table cleared + server reset every round"

    _bp_stage_reader
    _bp_round=0
    while :; do
        _bp_round=$((_bp_round + 1))
        _n20_tick
        if ! adb_purge_stale 1; then
            printf "${YEL_PRI}PROCMON device cleanup / adb server reset failed, skipping this round blind sweep, retrying in 2s${RST_PRI}\n"
            _warm B3 'Brute-force channel' Degraded 'device cleanup / adb server reset failed, skipping this round blind sweep'
            _warm_why Limited 'This brute-force round' 'Retry after 2s; no host/connecting half-open transports are left behind, and stale entries are not treated as usable ports'
            sleep 2
            continue
        fi
        rm -f "$_bp_hitf" \
              "$_bp_dir"/procmon_b*.tmp "$_bp_dir"/procmon_c*.tmp 2>/dev/null
        _bp_t0=0; _bp_t1=0
        if [ "$HAS_TIMEOUT" -eq 1 ]; then
            _bp_po=$(_tmo 3 adb connect "${IP}:${BRUTE_LO}" 2>&1)
            _bp_prc=$?
            if [ "$_bp_prc" -ge 124 ]; then
                printf "${YEL_PRI}PROCMON link timeout: wireless debugging may be off / IP temporarily unreachable; auto-reset next round${RST_PRI}\n"
                _warm B3 'Brute-force channel' Degraded 'link probe timed out (SYN DROPped, not RST)'
                _warm_why Limited 'This brute-force round' 'Auto-reset next round; prevents 20,000 ports with 20s timeouts from dragging the sweep into hours'
                sleep 2
                continue
            fi
            if connect_says_ok "$_bp_po"; then
                printf '%s\n' "$BRUTE_LO" > "$_bp_hitf"
            fi
        fi
        _bp_stage_shuffle
        _bp_stage_candidates
        _bp_stage_workers
        _bp_stage_counts
        _bp_stage_settle
        if [ -n "$_bp_hit" ]; then
            kill "$BRUTE_READER_PID" 2>/dev/null
            wait "$BRUTE_READER_PID" 2>/dev/null
            BRUTE_READER_PID=""
            { exec 3<&-; } 2>/dev/null
            rm -f "$_bp_hitf" "$_bp_inf" "$_bp_stopf" \
                  "$_bp_dir"/procmon_b*.tmp "$_bp_dir"/procmon_c*.tmp 2>/dev/null
            LAST_OK_PORT="$_bp_hit"
            printf "${GRN_PRI}PROCMON hit %s:%s (round %s)${RST_PRI}\n" \
                "$IP" "$_bp_hit" "$_bp_round"
            _warm B3 'Brute-force channel' OK "Hit $_bp_hit (round $_bp_round), workers/reader reaped"
            return 0
        fi
        if [ "$_bp_sum" -lt "$_bp_total" ]; then
            if [ ! -f "$_bp_stopf" ] && [ ! -s "$_bp_hitf" ] && [ ! -s "$_bp_inf" ]; then
                printf "${YEL_PRI}PROCMON round %s tried %s/%s, finishing early: link slowed down or wireless debugging was re-enabled, auto-reset next round${RST_PRI}\n" \
                    "$_bp_round" "$_bp_sum" "$_bp_total"
                sleep 2
            else
                printf 'PROCMON round %s tried %s/%s, finishing early (user input / hit validation handled), continuing the sweep\n' \
                    "$_bp_round" "$_bp_sum" "$_bp_total"
            fi
            continue
        fi
        _bp_stage_tune
    done
}

# Main menu: show the environment verdict and available actions.
show_menu() {
    printf '\n'
    printf "${CYA_PRI}1${RST_PRI}  Randomized concurrent brute-force of the connection port (%s-%s)\n" "$BRUTE_LO" "$BRUTE_HI"
    printf "${CYA_PRI}2${RST_PRI}  First-time pairing: enter the pairing code and port\n"
    printf '  You can also type a port and press Enter during the sweep for immediate priority\n'
    printf 'Choose 1/2 : '
}

# Failure hints, at most MAX_FAIL_HINT times to avoid screen spam.
fail_hint() {
    FAIL=$((FAIL + 1))
    if [ "$FAIL" -ge "$MAX_FAIL_HINT" ]; then
        printf "${RED_PRI}Failed %s times in a row: open \"Settings -> More settings -> Developer options -> Wireless debugging\",\n" "$FAIL"
        printf "Confirm Wi-Fi is connected and the toggle is on; pairing codes are one-time, and the pairing port is not the connection port.${RST_PRI}\n"
    else
        printf "${RED_PRI}Connection failed (%s/%s).${RST_PRI}\n" "$FAIL" "$MAX_FAIL_HINT"
    fi
    show_adb_state
    if [ "$PAIRED" -eq 1 ]; then
        printf "${YEL_PRI}Already paired: choosing 1 runs a concurrent sweep over %s-%s, or type a port and press Enter for priority.${RST_PRI}\n" \
            "$BRUTE_LO" "$BRUTE_HI"
        printf "${YEL_PRI}If offline/unauthorized: toggle wireless debugging off and on (the connection port changes), then copy the new port.${RST_PRI}\n"
    else
        printf "${YEL_PRI}If unauthorized: choose 2 to pair first; if offline: toggle wireless debugging off and on.${RST_PRI}\n"
    fi
    printf 'Showing the menu again...\n'
}

# Manual recovery loop; exits automatically once adb recovers, back to the main loop.
menu_loop() {
    while :; do
        _n20_tick
        if [ -z "$ADB" ]; then
            if resolve_adb; then
                printf "${GRN_PRI}Detected adb recovered: %s, auto-reconnecting...${RST_PRI}\n" "$ADB"
                try_reconnect && return 0
            fi
            [ -n "$PRIV_CMD" ] || resolve_priv
            if [ -n "$PRIV_CMD" ]; then return 2; fi
        fi
        _warm B2 'Manual connect' OK 'Menu shown (1 = sweep / 2 = pairing; Ctrl+C to exit)'
        show_menu
        _ml_ans=""
        read -r _ml_ans || { [ -n "$_ml_ans" ] || _bye; }
        parse_menu "$_ml_ans" || {
            printf "${RED_PRI}Invalid input; choose only 1 or 2 (spaces allowed).${RST_PRI}\n"
            _warm B2 'Manual connect' Failed "Invalid input this time ($_ml_ans)"
            _warm_why Harmless 'This input' 'Menu is shown again; no pairing code consumed, no failure counted'
            continue
        }

        if [ -z "$ADB" ]; then
            printf "${RED_PRI}adb is not ready, this choice was not executed (no pairing code/port consumed, no failure counted).${RST_PRI}\n"
            printf "${YEL_PRI}Fix adb per the \"Environment self-check\" above; the script re-probes every round once fixed.${RST_PRI}\n"
            printf 'Showing the menu again...\n'
            _warm B2 'Manual connect' Failed 'adb not ready, this choice was not executed'
            _warm_why Harmless 'This choice' 'No pairing code/port consumed, no failure counted; every round re-probes once fixed'
            continue
        fi

        if [ "$MENU_PICK" = "1" ]; then
            if brute_ports; then
                _warm B2 'Manual connect' OK "Sweep hit ${SERIAL:-$IP}"
                return 0
            fi
            _warm B2 'Manual connect' Failed 'Brute-force path failed to connect'
            _warm_why Fatal 'Brute-force path' 'Choose 2 to pair, or fix the directory/link; the script does not exit, the menu is shown again'
            fail_hint

        else
            printf 'WLAN pairing code:'
            _ml_code=""
        read -r _ml_code || { [ -n "$_ml_code" ] || _bye; }
            _ml_code=$(_trim "$_ml_code")
            if ! is_pair_code "$_ml_code"; then
                printf "${RED_PRI}The pairing code must be 6 digits.${RST_PRI}\n"
                continue
            fi
            printf "IP address and port %s:" "$IP"
            _ml_port=""
        read -r _ml_port || { [ -n "$_ml_port" ] || _bye; }
            _ml_port=$(_trim "$_ml_port")
            if ! is_port "$_ml_port"; then
                printf "${RED_PRI}The port must be digits only, 1~65535.${RST_PRI}\n"
                continue
            fi
            do_pair "$_ml_port" "$_ml_code"
            _dp_rc=$?
            if [ "$_dp_rc" -eq 0 ]; then
                _warm B2 'Manual connect' OK 'Paired and reconnected automatically'
                return 0
            fi
            if [ "$_dp_rc" -eq 1 ]; then
                _warm B2 'Manual connect' Failed 'Pairing did not succeed'
                _warm_why Fatal 'This pairing' 'Pairing codes are one-time; choose 1 for brute-force instead, the script does not exit'
                fail_hint; continue
            fi
            _warm B2 'Manual connect' Degraded 'Pairing took effect, but auto-discovery found no connection port'
            _warm_why Limited 'Auto-connect' 'Enter the port at the top of the main Wireless debugging page manually; it differs from the pairing dialog port'

            printf "${YEL_PRI}Pairing is in effect (valid long-term, no need to enter the code again).${RST_PRI}\n"
            printf "${YEL_PRI}Look at the IP address and port at the top of the main Wireless debugging page and enter its port;${RST_PRI}\n"
            printf "${YEL_PRI}it is not the port from the pairing dialog you just used.${RST_PRI}\n"
            printf "${YEL_PRI}Press Enter to try the known-good %s (last successful port first).${RST_PRI}\n" \
                "${LAST_OK_PORT:-$HINT_PORT}"
            while :; do
                printf "Connection port %s:" "$IP"
                _ml_conn=""
        read -r _ml_conn || { [ -n "$_ml_conn" ] || _bye; }
                _ml_conn=$(_trim "$_ml_conn")
                if [ -z "$_ml_conn" ]; then
                    _ml_conn="${LAST_OK_PORT:-$HINT_PORT}"
                fi
                if ! is_port "$_ml_conn"; then
                    printf "${RED_PRI}The port must be digits only, 1~65535; try again.${RST_PRI}\n"
                    continue
                fi
                if [ "$_ml_conn" = "$_ml_port" ]; then
                    printf "${RED_PRI}This is the same as the pairing port. The pairing port is only for pairing, not for connecting;${RST_PRI}\n"
                    printf "${RED_PRI}copy the different port at the top of the main Wireless debugging page.${RST_PRI}\n"
                    continue
                fi
                if try_port "$_ml_conn"; then
                    _warm B2 'Manual connect' OK "Asked-again port $_ml_conn connected"
                    return 0
                fi
                _warm B2 'Manual connect' Failed "Asked-again port $_ml_conn unreachable"
                _warm_why Fatal 'This connection' 'Back to the menu; pairing is already in effect, no need to enter the code again'
                break
            done
            fail_hint
        fi
    done
}

# [Layer ②/③ build] Assemble the remote script inside REMOTE_EOF and the awk program inside AWK_EOF
#   into one REMOTE, then splice PARAM_BLOCK (21 constants) and MIRROR_SRC (9 function groups)
#   into the block slot in one pass. _esc_paths computes _EP_SQ first for TMPD_PREF; there are no
#   placeholders, no sed expressions, no dual string-replacement paths. When sed is available the anchor lines
#   also pre-extract the awk copy; otherwise Layer ② self-builds it from the embedded AWK_EOF.
build_remote() {
    REMOTE=$(cat <<'REMOTE_EOF'
#!/system/bin/sh
# ---------------------------------------------------------------------------
# Layer ② remote script: pushed by Layer ①, runs under the shell identity obtained via adb shell / su.
#   PARAM_BLOCK (21 constants) and MIRROR_SRC (9 function groups) at the top are spliced in once by build_remote;
#   Layer ① defines the same MIRROR_SRC via eval, with no placeholders and no dual paths.
# ---------------------------------------------------------------------------
# PROCMON_BLOCK_SLOT
_warm_grp 'D Remote startup'
# [Environment cache] procmon_env persists CLK / NCPU / MemTotal / PAGESZ for reuse, saving
#   probe processes each session; bad values are rebuilt, and MemTotal is still actually read from /proc/meminfo
#   every frame, so the cached value is only a double fallback.
ENVF=""   # Assigned once TMPD is settled

# [D1 definition correction] The frame period is dictated only by M's absolute grid T0+n×ITV_US; W does not
#   accumulate periods with its own sleep, does not chase missed deadlines, does not re-anchor itself; the old self-compensating mechanism was removed wholesale.
#   Fractional sleep is used only for "coarse sleep before _ck_precise arrival" and "1ms mailbox fine poll",
#   a precondition of those two implementation means, not the source of the frame period.
_SLEEP_FRAC=1
sleep 0.001 2>/dev/null || _SLEEP_FRAC=0
if [ "$_SLEEP_FRAC" -eq 1 ]; then
    _warm D1 'Fine-grained wait' OK 'sleep supports fractional seconds (coarse sleep / 1ms mailbox poll; frame period dictated by M absolute grid)'
else
    _warm D1 'Fine-grained wait' Failed 'sleep does not support fractional seconds'
    _warm_why Fatal 'This session' 'The coarse sleep before precise arrival and the 1ms fine poll need fractional sleep; this device lacks it, so the monitoring loop is not entered'
fi
# [Sampling time source / D10] PREV_UP is the first field of /proc/uptime from the previous frame; awk uses
#   `dt = up_c - up_p` for frame-over-frame CPU; on the first frame or dt<0.01 / >60 it uses the dt_fb
#   constant. It only affects the divisor of the CPU number and is fully decoupled from frame output instants.
PREV_UP=""
_DT_FB=$INTERVAL

FIRST=1
# CR / NL / TAB are computed once outside the loop, so no command-substitution fork per round.
CR=$(printf '\r')          # Computed once outside the loop, saving one command substitution per round
NL='
'                        # literal newline: splits lines by pure parameter expansion, no tr/sed needed
_round=0

# [Mailbox directory] M↔W's CMD / ACK are plain files, placed in TMPD together with the double buffers, env, uidmap,
#   STAT/WARN/DIED (D2 verified writable regular files with a real `: >` probe).
#   mknod is no longer needed and there is no candidate-directory probing: devices where /sdcard's FUSE and SELinux deny
#   fifo_file:create also work - that is the entire reason the mailboxes were switched to plain files.

# On-disk directory for snapshots and baselines: prefer the script directory, fall back step by step to a writable one.
TMPD=""
for _td in "$TMPD_PREF" /data/local/tmp /sdcard/Download; do
    [ -d "$_td" ] || continue
    _tp="$_td/.procmon_probe.$$"
    if ( : > "$_tp" ) 2>/dev/null; then
        rm -f "$_tp" 2>/dev/null
        TMPD=$_td
        break
    fi
    rm -f "$_tp" 2>/dev/null
done
if [ -z "$TMPD" ]; then
    TMPD=.
    printf 'PROCMON warning: no common directory is writable, snapshots moved to the current dir\n' >&2
    _warm D2 'Snapshot dir' Degraded 'No common directory writable, snapshots moved to the current dir'
    _warm_why Limited 'Snapshot location' 'The current dir may be slower or read-only; double buffering still works, frame-over-frame CPU is not lost'
elif [ "$TMPD" != "$TMPD_PREF" ]; then
    printf 'PROCMON notice: script dir unusable, snapshots moved to %s\n' "$TMPD" >&2
    _warm D2 'Snapshot dir' Degraded "Script dir unusable, snapshots moved to $TMPD"
    _warm_why Harmless 'Snapshot location' 'Only the on-disk location changes; double buffering and collection definitions are unchanged'
else
    _warm D2 'Snapshot dir' OK "Preferred dir $TMPD_PREF writable (regular files); CMD/ACK mailboxes are plain files in the same dir, no mknod needed"
fi

# Environment cache read/write: reuse on a hit with valid fields, otherwise rebuild.
ENVF="$TMPD/procmon_env"
# [NAME stream sentinel] 3 bytes NUL+DEL+NUL, one cat of many cmdlines + one tr;
#   Layer ③ awk splits records by \001\177\001. If it cannot be created, TSEP is empty and awk falls back automatically.
TSEP="$TMPD/procmon_nul_sep"
printf '\000\177\000' > "$TSEP" 2>/dev/null || TSEP=""
# [USER name-table cache] uid->name is persisted by Layer ③ awk and reused across frames and sessions;
#   the three sources ps / ls / passwd are re-run only when a new uid appears or a cache row is missing.
UIDMAPF="$TMPD/procmon_uidmap"

_eok=0
if [ -f "$ENVF" ]; then
    read -r CLK NCPU MEMTOTAL PAGESZ 2>/dev/null < "$ENVF"
    if [ -n "$CLK" ] && [ -n "$NCPU" ] && [ -n "$MEMTOTAL" ] && [ -n "$PAGESZ" ]; then
        case "$CLK$NCPU$MEMTOTAL$PAGESZ" in
            *[!0-9]*) ;;
            *)
                if [ "$CLK" -gt 0 ] && [ "$NCPU" -gt 0 ] && \
                   [ "$MEMTOTAL" -gt 0 ] && [ "$PAGESZ" -gt 0 ] && \
                   [ "$NCPU" -le 1024 ] && [ "$MEMTOTAL" -le 1073741824 ] && \
                   [ "$CLK" -le 1000000 ] && [ "$PAGESZ" -le 1048576 ]; then
                    _eok=1
                fi ;;
        esac
    fi
fi
if [ "$_eok" -eq 0 ]; then
    CLK=$(getconf CLK_TCK 2>/dev/null); [ -n "$CLK" ] || CLK=100
    NCPU=$(nproc 2>/dev/null); [ -n "$NCPU" ] || NCPU=$(grep -c '^cpu[0-9]' /proc/stat)
    [ -n "$NCPU" ] || NCPU=1
    MEMTOTAL=$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null)
    [ -n "$MEMTOTAL" ] || MEMTOTAL=12582912
    PAGESZ=$(getconf PAGESIZE 2>/dev/null)
    case "$PAGESZ" in ''|*[!0-9]*) PAGESZ=4096 ;; esac
    printf '%s %s %s %s\n' "$CLK" "$NCPU" "$MEMTOTAL" "$PAGESZ" > "$ENVF" 2>/dev/null
    _warm D3 'Environment params' Repaired "procmon_env rebuilt (CLK=$CLK NCPU=$NCPU Mem=$MEMTOTAL KB PAGESZ=$PAGESZ)"
    _warm_why Harmless 'Startup time' '3 extra probe processes; MemTotal is actually read from /proc/meminfo every frame and overrides the cached value, which is not used for MEM'
else
    _warm D3 'Environment params' OK "procmon_env reused (CLK=$CLK NCPU=$NCPU Mem=$MEMTOTAL KB PAGESZ=$PAGESZ)"
fi

# [File layout] F_A / F_B are double-buffered baselines alternating per frame (7 fields such as pid->ticks
#   from the previous frame, persisted to save round trips); F_PROG is the Layer ③ awk program, with a first-line version stamp + last-line
#   `# PROCMON_ENGINE_END` sentinel; reuse if intact, otherwise self-build.
F_A="$TMPD/procmon_$$.a.tmp"        # Double-buffered baselines A/B, persisted to save round trips
F_B="$TMPD/procmon_$$.b.tmp"
F_PROG="$TMPD/procmon_engine.awk"
TAB=$(printf '\t')                     # Computed once outside the loop, no command substitution per round

# [Clock files] CMD / ACK are the two plain-file mailboxes M->W and W->M, written via .tmp+mv
#   atomic replacement and deduped by monotonically increasing seq; STAT / WARN / DIED are plain files too.
#   All live under TMPD with $$ in the filename; _clk_cleanup clears this session's or disappeared
#   processes' leftovers by PID. M is a child forked by W, parent and child share the same dir, no mknod needed.
CLK_CMD="$TMPD/procmon_clk_$$.cmd"
CLK_ACK="$TMPD/procmon_clk_$$.ack"
CLK_STAT="$TMPD/procmon_clk_$$.stat"
CLK_WARN="$TMPD/procmon_clk_$$.warn"
CLK_DIED="$TMPD/procmon_clk_$$.died"   # M leaves its death cause before exiting; W reads it when wrapping up
CLK_PID=""
# [Mailbox poll parameters] Layer ② local constants, not part of Layer ① decisions, so not in PARAM_BLOCK.
#   GO's receive latency never enters the phase (absorbed by the collection lead), so a 5ms coarse poll saves forks;
#   PAINTGO / ACK / READY / DONE use 1ms, and PAINTGO->paint directly determines the phase.
#   Coarse-sleep target: M waiting for READY / W waiting for GO use "expected instant - CLK_MBX_GUARD";
#   W waiting for PAINTGO uses "Tn-r̂ + CLK_PG_LATE" (read after M finishes writing). First
#   _ck_precise locks on, then the first read on wake takes it directly; the 1ms sleep poll is only a fallback; timeout =
#   sleep count × interval, with no date fork. Busy-wait parameters are kept but all passed as 0 (measured to
#   starve M's date forks, pushing σ from 6.5ms to 7.6~22.8ms).
CLK_POLL_FINE=0.001
CLK_POLL_GO=0.005
CLK_MAX_GO=300          # 5ms × 300 = 1.5s, W waiting for GO timeout (M abrupt-death detection)
CLK_MAX_FINE=1200       # 1ms × 1200 = 1.2s, M waiting for ACK / READY / DONE
CLK_MAX_PG=700          # 1ms × 700 = 0.7s, W waiting for PAINTGO
CLK_MBX_GUARD=20000     # Coarse-sleep lead in us: M waiting for READY / W waiting for GO
CLK_PG_LATE=3000        # W's PAINTGO coarse-sleep target = Tn-r̂+this value (read after M finishes writing)
_WARM_ANOM=""
_WARM_N=0
_clk_broken=0
CLK_SRC=""
CLK_N=6
# [Clock constants] ITV_US grid period, CLK_L release lead r̂ initial value, CLK_DEAD dead zone,
#   CLK_GUARD coarse-sleep margin; the jump threshold and GO lead bounds are injected here too.
CLK_L=$CLK_L0

# Time-source utility: strip leading zeros so $(( )) does not parse 08 as invalid octal.
_ck_ltrim0() {
    _ck_z=$1
    while :; do case "$_ck_z" in 0*) _ck_z=${_ck_z#0};; *) break;; esac; done
    [ -n "$_ck_z" ] || _ck_z=0
}
# Time-source utility: fill _US with the current instant; date6 / date3 split into a 9-digit looping axis of
#   "low 3 digits of seconds ×1e6 + microseconds", uptime normalizes its fractional digits; mksh's 32-bit
#   cannot hold a 16-digit integer, so only string trimming and small-range arithmetic are used throughout. On failure set _US empty and return 1.
_ck_now() {
    if [ "$CLK_SRC" = uptime ]; then
        read -r _ck_t _ck_r 2>/dev/null < /proc/uptime || { _US=""; return 1; }
        _ck_s=${_ck_t%%.*}; _ck_f=${_ck_t#*.}
        [ "$_ck_f" = "$_ck_t" ] && _ck_f=0
        case "$_ck_f" in ''|*[!0-9]*) _US=""; return 1 ;; esac
        case ${#_ck_f} in
            0) _ck_f=000000 ;; 1) _ck_f=${_ck_f}00000 ;;
            2) _ck_f=${_ck_f}0000 ;; 3) _ck_f=${_ck_f}000 ;;
            4) _ck_f=${_ck_f}00 ;;  5) _ck_f=${_ck_f}0 ;;
            6) : ;; *) _ck_f=$(printf '%.6s' "$_ck_f") ;;
        esac
        _ck_ltrim0 "$_ck_f"; _ck_b=$_ck_z
    else
        _ck_t=$(date "+%s%${CLK_N}N" 2>/dev/null) || { _US=""; return 1; }
        case "$_ck_t" in ''|*[!0-9]*) _US=""; return 1 ;; esac
        if [ "$CLK_N" -eq 6 ]; then
            _ck_s=${_ck_t%??????}; _ck_f=${_ck_t#$_ck_s}
        else
            _ck_s=${_ck_t%???}; _ck_f=${_ck_t#$_ck_s}
        fi
        _ck_ltrim0 "$_ck_f"; _ck_b=$_ck_z
        [ "$CLK_N" -eq 3 ] && _ck_b=$(( _ck_b * 1000 ))
    fi
    _ck_sl=${_ck_s%???}; _ck_s3=${_ck_s#$_ck_sl}
    _ck_ltrim0 "$_ck_s3"; _ck_a=$_ck_z
    _US=$(( _ck_a * 1000000 + _ck_b ))
    return 0
}
# Time-source utility: difference of two looping-axis readings, normalized to ±5e8us across a 1000s wrap; result in _CK_D.
_ck_diff() {
    _CK_D=$(( $2 - $1 ))
    [ "$_CK_D" -gt 500000000 ] && _CK_D=$(( _CK_D - 1000000000 ))
    [ "$_CK_D" -lt -500000000 ] && _CK_D=$(( _CK_D + 1000000000 ))
}
# Time-source utility: integer microseconds to fractional-second sleep; the precondition probe already guarantees fractional sleep support.
_ck_sleep_us() {
    _ck_rem=$1; [ "$_ck_rem" -gt 0 ] || return 0
    _ck_s=$(( _ck_rem / 1000000 )); _ck_f=$(( _ck_rem % 1000000 ))
    _ck_fs=$(printf '%06d' "$_ck_f")
    if [ "$_ck_s" -gt 0 ]; then sleep "$_ck_s.$_ck_fs"; else sleep "0.$_ck_fs"; fi
}
# Time-source utility: precise arrival at a target - coarse-sleep to CLK_GUARD us before it, then up to 40 _ck_now
#   busy-wait bites to lock on; on exhaustion set _CK_MISS=1, folded into WARN by M instead of returning silently.
_ck_precise() {
    _CK_MISS=0
    _ck_tgt=$1
    _ck_now || return 1
    _ck_diff "$_US" "$_ck_tgt"; _ck_rem=$_CK_D
    [ "$_ck_rem" -le 0 ] && return 0
    [ "$_ck_rem" -gt "$CLK_GUARD" ] && _ck_sleep_us $(( _ck_rem - CLK_GUARD ))
    _ck_spin=0
    while [ "$_ck_spin" -lt 40 ]; do
        _ck_now || return 1
        _ck_diff "$_US" "$_ck_tgt"; _ck_d=$_CK_D
        [ "$_ck_d" -le 0 ] && break
        _ck_spin=$(( _ck_spin + 1 ))
    done
    [ "$_ck_spin" -ge 40 ] && _CK_MISS=1
    return 0
}
# [Mailbox / write] Plain file + monotonically increasing seq + .tmp/mv atomic replacement. Single writer
#   (CMD written only by M, ACK only by W), so .tmp files never overwrite each other; mv is a same-dir
#   rename, and the reader reopens each time, so it never sees a half-written message.
_mbx_send() {
    _mb_f=$1; _mb_seq=$2; shift 2
    printf '%s %s\n' "$_mb_seq" "$*" > "$_mb_f.tmp" 2>/dev/null || return 1
    mv -f "$_mb_f.tmp" "$_mb_f" 2>/dev/null || return 1
    return 0
}
# [Mailbox / read] Wait for a new message whose seq is greater than _mb_last:
#   ① When _mb_at is non-empty, first _ck_precise coarse-sleeps and locks onto the target (looping axis, us);
#   ② Optional "pure busy-wait _mb_spinmax times, then sleep poll": measured 600 busy-wait iterations
#      starve M's date forks (σ rises to 7.6~22.8ms instead), so all callers pass 0 now,
#      and phase accuracy is guaranteed by "coarse-sleep until the message should already be written + first-read direct fetch".
#   ③ seq unchanged = the file still holds the already-consumed old message, so skip it (anti-coalescing / anti-duplicate-release);
#   ④ Token mismatch or sleep count over _mb_max -> return 1 and set _MBX_ERR,
#      so the caller goes through _ck_die / _clk_abort, never releasing silently or mistaking an old frame for a new one.
#   The busy-wait phase does not count toward the timeout (_mb_i increments only in the sleep branch), so the timeout bound is unchanged.
#   On success set _MBX_SEQ / _MBX_TOK / _MBX_REST (payload verbatim; the caller splits the fields itself).
_mbx_wait() {
    _mb_f=$1; _mb_tok=$2; _mb_last=$3; _mb_at=$4; _mb_sleep=$5; _mb_max=$6
    _mb_spinmax=${7:-0}
    _MBX_ERR=""
    if [ -n "$_mb_at" ]; then
        _ck_precise "$_mb_at" || { _MBX_ERR='Coarse-sleep timestamp failed (time source unavailable)'; return 1; }
    fi
    _mb_i=0; _mb_spin=0
    while [ "$_mb_i" -lt "$_mb_max" ]; do
        _mb_seq=""; _mb_t=""; _mb_r=""
        if [ -r "$_mb_f" ]; then
            read -r _mb_seq _mb_t _mb_r 2>/dev/null < "$_mb_f" || :
        fi
        case "$_mb_seq" in
            ''|*[!0-9]*) ;;
            *) if [ "$_mb_seq" -gt "$_mb_last" ]; then
                   if [ "$_mb_t" != "$_mb_tok" ]; then
                       _MBX_ERR="Token validation failed (expected $_mb_tok, got $_mb_t)"
                       return 1
                   fi
                   _MBX_SEQ=$_mb_seq; _MBX_TOK=$_mb_t; _MBX_REST=$_mb_r
                   return 0
               fi ;;
        esac
        if [ "$_mb_spin" -lt "$_mb_spinmax" ]; then
            _mb_spin=$(( _mb_spin + 1 ))
        else
            sleep "$_mb_sleep"
            _mb_i=$(( _mb_i + 1 ))
        fi
    done
    _MBX_ERR="Poll timeout ($_mb_max×$_mb_sleep, peer wrote no new message)"
    return 1
}
# [Exit contract / handshake failure] Any W-side mailbox read / write / timestamp failure reports
#   "which stage broke + severity + impact target" and sets _clk_broken; M's death cause is read from
#   CLK_DIED and appended to the diagnosis. After _clear at the end of while, exit 70 so Layer ①
#   prints F1 "monitoring interrupted" instead of a false "user interrupted".
_clk_abort() {
    # [Idempotency] Diagnose only once per session: multiple handshake exits or signal reentries all fold into the first
    #   death cause, avoiding two accumulations of the D11 Failed card + why into _WARM_ANOM.
    [ "${_clk_broken:-0}" -eq 1 ] && return 0
    _clk_broken=1
    _cm=""
    [ -s "$CLK_DIED" ] && read -r _cm 2>/dev/null < "$CLK_DIED"
    if [ -n "$_cm" ]; then
        _cm_msg="Clock handshake aborted: $1 (M-side cause: $_cm)"
    else
        _cm_msg="Clock handshake aborted: $1 (M left no cause: SIGKILL / system reaped / .died unwritable; pid=${CLK_PID:-?})"
    fi
    _warm D11 'External module' Failed "$_cm_msg"
    _warm_why Fatal 'External module' 'External clock link broken; this monitoring round ends, main loop auto-reconnects after 1s'
    _clk_broken=1
}
# M leaves one line with a specific death cause before exiting; W's _clk_abort reads it. Poll timeout / token mismatch / unwritable mailbox all end up here.
_ck_die() { printf '%s\n' "$1" > "$CLK_DIED" 2>/dev/null; }

# [M / external clock process] Independent background process with stdout/stderr fully closed; it commands W only
#   through the two plain-file mailboxes CMD/ACK. Per frame:
#     ① Arrive precisely at Tn-lead and write GO (t_emit, carrying this frame's r̂ for W's coarse sleep); lead
#        adapts fast-up/slow-down with the previous frame's proc, clamped to [250000, 400000]us;
#     ② Read ACK and stamp t_ack, read READY to get collection time proc;
#     ③ Compare the /proc/uptime monotonic axis against the wall-clock axis: only when the "difference of
#        increments between adjacent frames" of the two axes exceeds CLK_JUMP_US is a REALTIME clock change
#        confirmed -> warn and re-anchor the grid at frame end; a large |t_emit−GO| only means precise arrival
#        did not lock on (coarse-sleep / busy-wait offset), not a clock change and no re-anchor, avoiding per-frame
#        false positives on real devices and the grid drifting with the error;
#     ④ Wait precisely until Tn-r̂ to write PAINTGO, read DONE to get t_paint;
#     ⑤ Derive err = t_paint−Tn, RTT = t_ack−t_emit, proc = t_ready−t_recv;
#        only when |err| exceeds the dead zone is r̂ updated with the 0.3r̂+0.7(release->paint) first-order prediction;
#     ⑥ Persist the 9 STAT fields; WARN writes only fixed "warning categories" (per-frame numeric details
#        are in the 9 STAT fields), no duplicate writes of the same category, zero truncation on normal frames.
#   After writing GO, M must wait for W's ACK before writing PAINTGO, so the CMD mailbox never sees
#   "GO overwritten before being read"; likewise for ACK (W writes READY only after M consumes ACK).
#   Every M-side exit writes one death-cause line before exiting (including the 5 token/frame-number/payload checks and poll timeouts); W's GO / PAINTGO read and validation failures are all folded into _clk_abort.
_ck_monitor() {
    exec >/dev/null 2>&1
    _ck_now || { _ck_die 'Initial timestamp failed (time source unavailable)'; exit 1; }
    _ck_Tn=$_US
    _ck_lead=$CLK_LEAD_MIN
    _ck_pe=0
    _ck_wlast=""
    _ck_prev_emit=""     # Previous frame's GO timestamp (wall-clock axis / date)
    _ck_prev_mono=""     # Previous frame's GO timestamp (monotonic axis / proc uptime)
    _ck_cseq=0          # CMD mailbox: written by M, +1 per message
    _ck_aseq=0          # ACK mailbox: last seq consumed by M
    while :; do
        _ck_Tn=$(( (_ck_Tn + ITV_US) % 1000000000 ))
        _ck_jump=""
        _ck_reanchor=""
        _ck_GO=$(( _ck_Tn - _ck_lead ))
        [ "$_ck_GO" -lt 0 ] && _ck_GO=$(( _ck_GO + 1000000000 ))
        _ck_precise "$_ck_GO" || { _ck_die 'GO precise arrival failed (time source unavailable)'; break; }
        _ck_m1=${_CK_MISS:-0}
        _ck_now || { _ck_die 'GO timestamp failed (time source unavailable)'; break; }
        _ck_emit=$_US
        # Monotonic reference: temporarily switch to the /proc/uptime axis for one read, sharing the same 1000s loop as the wall-clock axis.
        #   A difference of adjacent-frame increments between the two axes beyond the threshold = wall clock was changed; if unreadable, do not judge a clock change this frame,
        #   preferring no report over misreporting "coarse-sleep / busy-wait did not lock on" as a clock change.
        _ck_mono=""
        _ck_src_save=$CLK_SRC
        CLK_SRC=uptime
        _ck_now && _ck_mono=$_US
        CLK_SRC=$_ck_src_save
        _ck_diff "$_ck_GO" "$_ck_emit"; _ck_jd=$_CK_D
        _ck_ja=$_ck_jd; [ "$_ck_ja" -lt 0 ] && _ck_ja=$(( -_ck_ja ))
        if [ -n "$_ck_prev_emit" ] && [ -n "$_ck_prev_mono" ] && [ -n "$_ck_mono" ]; then
            _ck_diff "$_ck_prev_emit" "$_ck_emit"; _ck_wadv=$_CK_D
            _ck_diff "$_ck_prev_mono" "$_ck_mono"; _ck_madv=$_CK_D
            _ck_skew=$(( _ck_wadv - _ck_madv ))
            _ck_sa=$_ck_skew; [ "$_ck_sa" -lt 0 ] && _ck_sa=$(( -_ck_sa ))
            if [ "$_ck_sa" -gt "$CLK_JUMP_US" ]; then
                _ck_reanchor=$_US
                _ck_jump="Time source jumped, grid re-anchored"
            fi
        fi
        _ck_prev_emit=$_ck_emit
        _ck_prev_mono=$_ck_mono
        _ck_cseq=$(( _ck_cseq + 1 ))
        _mbx_send "$CLK_CMD" "$_ck_cseq" GO "$_ck_emit" "$_ck_Tn" "$CLK_L" \
            || { _ck_die 'GO write to CMD mailbox failed'; break; }
        _mbx_wait "$CLK_ACK" ACK "$_ck_aseq" "" "$CLK_POLL_FINE" "$CLK_MAX_FINE" 0 \
            || { _ck_die "ACK read failed ($_MBX_ERR)"; break; }
        _ck_aseq=$_MBX_SEQ
        set -f; set -- $_MBX_REST; set +f
        _ck_recv=$1; _ck_Tn2=$2
        [ "$_ck_Tn2" = "$_ck_Tn" ] || { _ck_die "ACK frame-number validation failed (sent $_ck_Tn / got $_ck_Tn2)"; break; }
        case "$_ck_recv$_ck_Tn2" in ''|*[!0-9]*) _ck_die 'ACK payload non-numeric'; break ;; esac
        _ck_now || { _ck_die 'ACK timestamp failed (time source unavailable)'; break; }
        _ck_ack=$_US                                                  # ③ t_ack
        # READY coarse-sleeps to Tn−r̂−GUARD then 1ms fine polls: all collection jitter is absorbed by this wait.
        _ck_rdy_at=$(( _ck_Tn2 - CLK_L - CLK_MBX_GUARD ))
        [ "$_ck_rdy_at" -lt 0 ] && _ck_rdy_at=$(( _ck_rdy_at + 1000000000 ))
        _mbx_wait "$CLK_ACK" READY "$_ck_aseq" "$_ck_rdy_at" "$CLK_POLL_FINE" "$CLK_MAX_FINE" 0 \
            || { _ck_die "READY read failed ($_MBX_ERR)"; break; }
        _ck_aseq=$_MBX_SEQ
        set -f; set -- $_MBX_REST; set +f
        _ck_ready=$1
        case "$_ck_ready" in ''|*[!0-9]*) _ck_die 'READY payload non-numeric'; break ;; esac
        _ck_PG=$(( _ck_Tn2 - CLK_L ))
        [ "$_ck_PG" -lt 0 ] && _ck_PG=$(( _ck_PG + 1000000000 ))
        _ck_precise "$_ck_PG" || { _ck_die 'PAINTGO precise arrival failed (time source unavailable)'; break; }
        _ck_miss=$(( ${_ck_m1:-0} + ${_CK_MISS:-0} ))
        _ck_now || { _ck_die 'PAINTGO timestamp failed (time source unavailable)'; break; }
        _ck_pgemit=$_US
        _ck_cseq=$(( _ck_cseq + 1 ))
        _mbx_send "$CLK_CMD" "$_ck_cseq" PAINTGO \
            || { _ck_die 'PAINTGO write to CMD mailbox failed'; break; }
        _mbx_wait "$CLK_ACK" DONE "$_ck_aseq" "" "$CLK_POLL_FINE" "$CLK_MAX_FINE" 0 \
            || { _ck_die "DONE read failed ($_MBX_ERR)"; break; }
        _ck_aseq=$_MBX_SEQ
        set -f; set -- $_MBX_REST; set +f
        _ck_paint=$1; _ck_recv2=$2
        [ "$_ck_recv2" = "$_ck_recv" ] || { _ck_die "DONE frame-number validation failed (ACK recv=$_ck_recv / DONE recv=$_ck_recv2)"; break; }
        case "$_ck_paint$_ck_recv2" in ''|*[!0-9]*) _ck_die 'DONE payload non-numeric'; break ;; esac
        _ck_diff "$_ck_Tn2"    "$_ck_paint"; _ck_err=$_CK_D           # Phase error err = t_paint − Tn
        _ck_diff "$_ck_emit"   "$_ck_ack";   _ck_RTT=$_CK_D           # Round trip RTT = t_ack − t_emit
        _ck_diff "$_ck_recv"   "$_ck_ready"; _ck_proc=$_CK_D         # Collection time proc = t_ready − t_recv
        _ck_diff "$_ck_pgemit" "$_ck_paint"; _ck_pg=$_CK_D            # Release->paint, fed to the r̂ first-order prediction
        [ "$_ck_proc" -lt 0 ] && _ck_proc=0
        _ck_ae=$_ck_err; [ "$_ck_ae" -lt 0 ] && _ck_ae=$(( -_ck_ae ))
        if [ -z "$_ck_jump" ] && [ "$_ck_ae" -gt "$CLK_DEAD" ]; then
            CLK_L=$(( (CLK_L * 30 + _ck_pg * 70) / 100 ))
            [ "$CLK_L" -lt 500 ] && CLK_L=500
            [ "$CLK_L" -gt 30000 ] && CLK_L=30000
        fi
        if [ "$_ck_proc" -gt "$_ck_pe" ]; then
            _ck_pe=$_ck_proc
        else
            _ck_pe=$(( (_ck_pe * 70 + _ck_proc * 30) / 100 ))
        fi
        _ck_lead=$(( _ck_pe + CLK_LEAD_MARGIN ))
        [ "$_ck_lead" -lt "$CLK_LEAD_MIN" ] && _ck_lead=$CLK_LEAD_MIN
        [ "$_ck_lead" -gt "$CLK_LEAD_MAX" ] && _ck_lead=$CLK_LEAD_MAX
        printf '%s %s %s %s %s %s %s %s %s\n' "$_ck_emit" "$_ck_recv" "$_ck_ack" \
            "$_ck_paint" "$_ck_Tn2" "$_ck_err" "$_ck_RTT" "$_ck_proc" "$CLK_L" \
            > "$CLK_STAT.tmp" 2>/dev/null && mv -f "$CLK_STAT.tmp" "$CLK_STAT" 2>/dev/null
        # [E4 no screen spam] WARN writes only fixed warning categories: the old wording embedded per-frame varying
        #   _ck_err/_ck_proc/_ck_RTT or jump microseconds, so content-comparison dedup failed completely,
        #   M wrote every frame and W printed E4 Degraded every frame. Numeric details are still fully in the 9 STAT fields.
        _ck_wnew=""
        if [ -n "$_ck_jump" ]; then
            _ck_wnew="$_ck_jump"
        elif [ "$_ck_proc" -gt 240000 ] || [ "$_ck_RTT" -gt 100000 ] || \
             [ "$_ck_ae" -gt 15000 ] || [ "${_ck_miss:-0}" -gt 0 ] || \
             [ "${_ck_ja:-0}" -gt "$CLK_JUMP_US" ]; then
            _ck_wnew="Phase deviation exceeded threshold (see STAT for details)"
        fi
        if [ "$_ck_wnew" != "$_ck_wlast" ]; then
            if [ -n "$_ck_wnew" ]; then
                printf '%s\n' "$_ck_wnew" > "$CLK_WARN" 2>/dev/null
            else
                : > "$CLK_WARN" 2>/dev/null
            fi
            _ck_wlast=$_ck_wnew
        fi
        [ -n "$_ck_reanchor" ] && _ck_Tn=$_ck_reanchor
    done
}

rm -f "$TMPD"/procmon_*.tmp 2>/dev/null
: > "$F_A" 2>/dev/null
: > "$F_B" 2>/dev/null
# [Cleanup by PID] Delete this session's (PID=$$), /proc-disappeared, or historical leftovers whose /proc/<PID>/stat
#   state is Z (zombie, parent has not waited); keep files of other live instances
#   so a reconnect window cannot delete the other side's mailboxes by mistake. The CMD/ACK mailboxes, their .tmp,
#   STAT/WARN/DIED and .stat.tmp are all plain files under the same glob, covered in one pass.
_clk_cleanup() {
    for _cf in "$TMPD"/procmon_clk_*; do
        [ -e "$_cf" ] || continue
        _cp=${_cf##*procmon_clk_}; _cp=${_cp%%.*}
        case "$_cp" in ''|*[!0-9]*) continue ;; esac
        _cz=""
        if [ -r "/proc/$_cp/stat" ]; then
            IFS= read -r _czl 2>/dev/null < "/proc/$_cp/stat" || _czl=""
            _cz=${_czl##*) }
            _cz=${_cz%% *}
        fi
        if [ "$_cp" = "$$" ] || [ ! -d "/proc/$_cp" ] || [ "$_cz" = Z ]; then
            rm -f "$_cf" 2>/dev/null
        fi
    done
}
# Exit cleanup: delete double-buffered baselines, terminate and reap M, clean mailboxes and clock files by PID.
#   [Critical] Do not install an EXIT trap - a command-substitution subshell running trap 0 would delete the baselines,
#   permanently breaking frame-over-frame CPU and yellow change rates; the signal trap owns cleanup exclusively.
_clear() {
    # [Idempotency] Signal reentry returns immediately, without repeatedly kill/wait-ing the same M; keep CLK_PID
    #   so _clk_abort's diagnostic text can read the pid (clearing it degrades to '?').
    [ "${_CLR_DONE:-0}" -eq 1 ] && return 0
    _CLR_DONE=1
    rm -f "$F_A" "$F_B" 2>/dev/null
    if [ -n "$CLK_PID" ]; then
        kill "$CLK_PID" 2>/dev/null
        wait "$CLK_PID" 2>/dev/null
    fi
    _clk_cleanup
}
trap '_clear; exit 0' INT TERM HUP QUIT

_fp_ok=0
if [ -f "$F_PROG" ]; then
    IFS= read -r _fp_v 2>/dev/null < "$F_PROG" || _fp_v=""
    if [ "$_fp_v" = "# PROCMON_ENGINE_VER=$ENGINE_VER" ]; then
        _fp_last=""
        while IFS= read -r _fp_l; do _fp_last=$_fp_l; done < "$F_PROG"
        [ "$_fp_last" = "# PROCMON_ENGINE_END" ] && _fp_ok=1
    fi
fi
if [ "$_fp_ok" -eq 1 ]; then
    _warm D4 'Engine files' OK 'Version stamp / last-line sentinel dual check passed, reusing'
else
    _warm D4 'Engine files' Degraded 'Missing / old version / half-written, self-built from embedded AWK_EOF copy'
    _warm_why Harmless 'Engine source' 'Byte-identical to the copy pre-extracted by Layer ① sed; collection logic unchanged'
fi
if [ "$_fp_ok" -eq 0 ]; then
printf '# PROCMON_ENGINE_VER=%s\n' "$ENGINE_VER" > "$F_PROG"
# ---------------------------------------------------------------------------
# Layer ③ awk program: input is a list of /proc/[0-9]*/stat paths (or degraded
#   lines from shell collection), output is "@D diagnostic first line + header + Top rows".
#   It only reads /proc and a few system files; on non-zero rc Layer ② prints a diagnostic inside the command substitution,
#   stderr is not mixed into OUT. stdout is pure data only, status goes to rc, content goes to OUT.
# ---------------------------------------------------------------------------
cat <<'AWK_EOF' >> "$F_PROG"
        function abs(x) { return x < 0 ? -x : x }
# BEGIN: define NUL / SEP / color sequences; actually read MemTotal from /proc/meminfo
#   to override the injected value; read total ticks from /proc/stat; restore
#   pid->(utime,stime,cpu,mem,score,start) from the previous frame's baseline file; write this frame's total ticks into curf
#   as the first line @T, for the next frame's system-level Δt.
#   Under the compiled one-true-awk, sprintf("%c",0) returns an empty string, so NUL is unreliable;
#   first_sep() skips the index fast path and falls back to a per-character scan; SEP / esc use \ddd
#   literals, and color is enabled only when length(esc)==1.
        BEGIN {
            NUL = sprintf("%c", 0)
            SEP = "\001"
            esc = "\033"
            if (user_w + 0 < 4) user_w = 18   # Fall back to USER_W=18 when the injection is missing
            if (name_max + 0 < 16) name_max = 3072
            if (length(esc) == 1) {
                RED = esc "[1;31m"; YEL = esc "[1;33m"
                REV = esc "[1;7;33m"; RST = esc "[0m"
            } else {
                RED = ""; YEL = ""; REV = ""; RST = ""
            }
            tn = 0
            mt = memtotal + 0
            while ((getline ml < "/proc/meminfo") > 0) {
                if (index(ml, "MemTotal:") == 1) {
                    nk = split(ml, ma, /[ \t]+/)
                    if (nk >= 2 && ma[2] ~ /^[0-9]+$/ && ma[2] + 0 > 0) mt = ma[2] + 0
                    break
                }
            }
            close("/proc/meminfo")
            if (dt_fb + 0 <= 0) dt_fb = interval
            tot_c = 0
            while ((getline sl < "/proc/stat") > 0) {
                if (index(sl, "cpu ") == 1) {
                    nt = split(sl, sa, " ")
                    for (i = 2; i <= nt; i++)
                        if (sa[i] ~ /^[0-9]+$/) tot_c += sa[i] + 0
                    break
                }
            }
            close("/proc/stat")
            tot_p = 0
            while ((getline pl < prevf) > 0) {
                if (index(pl, "@T ") == 1) { tot_p = substr(pl, 4) + 0; continue }
                nk = split(pl, pf, " ")
                if (nk >= 7) {
                    p = pf[1]
                    last_tu[p]=pf[2]; last_ts[p]=pf[3]
                    last_cpu[p]=pf[4]; last_mem[p]=pf[5]; last_score[p]=pf[6]
                    last_start[p]=pf[7]
                    seen[p]=1
                }
            }
            close(prevf)
            printf "@T %.0f\n", tot_c > curf
        }
        {
# Main record: awk mode reads stat files directly with getline (C-level open, zero fork);
#   shell mode reads "path<TAB>stat line". When parsing comm parentheses, scan all `) `
#   and take the last position followed by a state letter, avoiding right parentheses inside the process name.
            if (mode == "awk") {
                statf = $0
                dir = substr(statf, 1, length(statf) - 5)   # Strip trailing "/stat", zero regex
                np = split(dir, pp, "/")
                pid = pp[np] + 0
                if ((getline statline < statf) <= 0) { close(statf); next }
                close(statf)
            } else {
                p1 = index($0, tab); if (p1 == 0) next
                statf = substr($0, 1, p1 - 1)
                statline = substr($0, p1 + 1)
                dir = substr(statf, 1, length(statf) - 5)
                np = split(dir, pp, "/")
                pid = pp[np] + 0
            }

            op = index(statline, "(")
            if (op == 0) next
            tail = substr(statline, op + 1)
            scan = tail; off = 0; rest = ""; endpos = 0
            while (1) {
                qi = index(scan, ") ")
                if (qi == 0) break
                cand = substr(scan, qi + 2)
                if (substr(cand,1,1) ~ /^[A-Za-z]$/ && substr(cand,2,1) == " ") {
                    rest = cand; endpos = off + qi
                }
                off += qi + 1
                scan = cand
            }
            if (endpos == 0) next
            name = substr(tail, 1, endpos - 1)
            if (name == "") name = "-"

            k = split(rest, f, " ")
            if (k < 13) next
            u = f[12] + 0; st = f[13] + 0; state = f[1]
            start = (k >= 20) ? f[20] : ""
            rss_pg = (k >= 22) ? f[22] + 0 : 0
            if (rss_pg < 0) rss_pg = 0

            if ((pid in seen) && (last_start[pid] + 0 == start + 0)) {
                du = u - last_tu[pid]; ds = st - last_ts[pid]
                if (du < 0) du = 0
                if (ds < 0) ds = 0
            } else { du = 0; ds = 0 }

# CPU: prefer normalization by the system total ticks difference dtk (when dtk ≥ ncpu and < tot_c,
#   cpu = (du+ds)/dtk×100); otherwise fall back to the sampling time source dt = up_c−up_p, clamp out-of-range with
#   dt_fb, then divide by CLK_TCK×dt×NCPU. u/st = stat fields 14/15, RSS = stat field 24;
#   the main script does not read statm (the self-monitoring script is a separate diagnostic definition, reading statm field 2, same source).
            dtk = tot_c - tot_p
            if (tot_p > 0 && dtk >= ncpu && dtk < tot_c) {
                cpu = (du + ds) / dtk * 100.0
            } else {
                dt = up_c - up_p
                if (up_p == "" || dt < 0.01 || dt > 60) dt = dt_fb
                cpu = (du + ds) / clk / dt * 100.0 / ncpu
            }
            if (cpu < 0) cpu = 0
            mem = (rss_pg * pagesz / 1024 / mt) * 100.0
            score = (cpu + mem) / 2

# Decision: red = CPU≥EXT_CPU or MEM≥EXT_MEM (all 6 fields of the row red);
#   yellow = not red and CPU>WARN_CPU or MEM>WARN_MEM, and a column's frame-over-frame change rate
#   strictly > REL_PCT turns only that column yellow. The first frame skips frame-over-frame comparison.
            row_red = (cpu >= ext_cpu || mem >= ext_mem) ? 1 : 0
            r_cpu = 0; r_mem = 0; r_score = 0
            if (!first && (pid in seen) && (cpu > warn_cpu || mem > warn_mem)) {
                if (last_cpu[pid] > 0.01 &&
                    abs(cpu-last_cpu[pid]) / last_cpu[pid] * 100 > rel_pct) r_cpu = 1
                if (last_mem[pid] > 0.01 &&
                    abs(mem-last_mem[pid]) / last_mem[pid] * 100 > rel_pct) r_mem = 1
                if (last_score[pid] > 0.01 &&
                    abs(score-last_score[pid]) / last_score[pid] * 100 > rel_pct) r_score = 1
            }

# Write this frame's 7 fields into curf as the next frame's baseline; Top keeps the SCORE top N rows by insertion sort.
            printf "%d %.0f %.0f %.10g %.10g %.10g %.0f\n", \
                pid, u, st, cpu, mem, score, start + 0 > curf

            if (tn < topn || score > bs[tn]) {
                kk = tn < topn ? tn + 1 : topn
                if (tn < topn) tn++
                while (kk > 1 && bs[kk-1] < score) {
                    bs[kk] = bs[kk-1]; tl[kk] = tl[kk-1]; kk--
                }
                bs[kk] = score
                tl[kk] = pid SUBSEP cpu SUBSEP mem SUBSEP name SUBSEP \
                         row_red SUBSEP r_cpu SUBSEP r_mem SUBSEP r_score SUBSEP state
            }
            next
        }
# NUL location: prefer index(NUL), fall back to a per-character control-character scan when unreliable.
        function first_sep(s,   m, i, c, n) {
            if (length(NUL) == 1) {
                m = index(s, NUL)
                if (m > 0) return m
            }
            n = length(s)
            for (i = 1; i <= n; i++) {
                c = substr(s, i, 1)
                if (c < " " || c > "~") return i
            }
            return 0
        }
# Read /proc/PID/cmdline and take argv0 before the first NUL; a first byte of NUL means a zombie / kernel thread.
        function proc_arg0(pid,   f, line, z) {
            f = "/proc/" pid "/cmdline"
            line = ""
            if ((getline line < f) > 0) {
                close(f)
                z = first_sep(line)
                if (z == 1) line = ""                 # First byte is NUL: zombie / kernel thread
                else if (z > 1) line = substr(line, 1, z - 1)
            } else close(f)
            return line
        }
# Read the second field of Uid: in /proc/PID/status as USER-mapping input.
        function proc_uid(pid,   f, ln, a) {
            f = "/proc/" pid "/status"
            a[1] = ""; a[2] = ""
            while ((getline ln < f) > 0) {
                if (ln ~ /^Uid:/) { split(ln, a, /[ \t]+/); break }
            }
            close(f)
            return (a[2] == "") ? "" : a[2]
        }
# USER: recomputed every frame. 10000..19999 -> u{userId}_a{appId-10000};
#   90000..99999 -> u{userId}_i{appId-90000}; other uids first look up ps / ls -ld
#   / passwd for a name, then normalize and re-add userId.
        function uid_name(u,   q, ap, n) {
            if (u == "") return "-"
            u = u + 0
            q = int(u / 100000); ap = u - q * 100000
            if (ap >= 10000 && ap <= 19999) return "u" q "_a" (ap - 10000)
            if (ap >= 90000 && ap <= 99999) return "u" q "_i" (ap - 90000)
            n = UN[ap]
            if (n == "") return "" u
            sub(/^u[0-9]+_/, "", n)          # ps may already carry u1_, normalize then re-add userId
            return "u" q "_" n
        }
# Fixed-width truncation: over-width takes the first w-1 chars + '+'. Used only for the USER fixed-width column and NAME's
#   two degraded fallbacks (argv0 / [comm]); the stream main path emits nm_s = nm verbatim,
#   without NAME_MAX truncation, last column zero width.
        function fit(s, w) {
            if (length(s) > w) return substr(s, 1, w - 1) "+"
            return s
        }
# After toybox tr replaces NUL and other control characters in cmdline with SEP, restore the full argument string.
        function args_strip(s,   n, av, a0, pp, m, i, out) {
            n = split(s, av, SEP)
            a0 = av[1]
            m = split(a0, pp, "/"); a0 = (m ? pp[m] : "")
            out = a0
            while (n > 1 && av[n] == "") n--
            for (i = 2; i <= n; i++) out = out (out == "" ? "" : " ") av[i]
            sub(/ +$/, "", out)
            return out
        }
# END: resolve USER, batch-fetch cmdlines, lay out and output the header and Top rows.
        END {
# Column widths: PID 7 / CPU·MEM 6 / USER 18 / SCORE = header length + 4; NAME last column zero width.
            a_pid = 7; a_cpu = 6; a_mem = 6   # 2 decimals need width 6 (100.00)
            a_user = user_w + 0
            if (a_user < 4) a_user = 18       # Fall back to 18 on an abnormal injected value
            gap = "  "
            gap_ms = gap gap " "             # 5 spaces: alignment when CPU/MEM column width is 6
            score_pad = 4
            s_head = "SCORE (CPU+MEM)/2"
            a_score = length(s_head) + score_pad
            hfmt = "%-" a_pid "s" gap "%-" a_user "s" gap "%" a_cpu "s" gap "%" a_mem "s" gap_ms "%-" a_score "s" gap "%s\n"
            arg0_hit = 0; arg0_fall = 0; n_r = 0

            if (tn > 0) {
# USER name-table cache: first read back the uid->name from the previous frame / session; skip bad rows (no TAB / empty name).
#   UOF[] (Uid: recomputed from /proc/PID/status every frame) and NEED[] are still rebuilt every frame,
#   the cache only saves the forks of the three external sources ps / ls / passwd.
                if (uidmap != "") {
                    while ((getline ul < uidmap) > 0) {
                        uz = index(ul, "\t")
                        if (uz < 2) continue
                        uk = substr(ul, 1, uz - 1) + 0
                        uv = substr(ul, uz + 1)
                        if (uv != "" && uk >= 0) UN[uk] = uv
                    }
                    close(uidmap)
                }
                for (k = 1; k <= tn; k++) {
                    split(tl[k], v, SUBSEP)
                    up = v[1] + 0
                    UOF[up] = proc_uid(up)
                    if (UOF[up] == "") continue
                    uidx = UOF[up] + 0
                    uap = uidx - int(uidx / 100000) * 100000
                    if (uap < 10000) NEED[uap] = up
                }
# The three name sources run only on a cache miss; afterwards the full UN[] is overwritten back into the cache,
#   so the next frame / next session hits directly. A newly seen uid triggers one re-query automatically.
                _miss = 0
                for (uap in NEED) if (!(uap in UN)) _miss = 1
                if (_miss) {
# USER name source 1: ps -A -o PID,USER, taking names only for non-app-class uids.
                    cmd = "{ ps -A -o PID,USER 2>/dev/null || " \
                          "ps -A -o PID=,USER= 2>/dev/null; } 2>/dev/null"
                    while ((cmd | getline unl) > 0) {
                        sub(/^[ \t]+/, "", unl)
                        nk = split(unl, una, /[ \t]+/)
                        if (nk < 2) continue
                        up = una[1] + 0; unm = una[2]
                        if (up == 0 || !(up in UOF)) continue   # Header row / not on this screen
                        uidx = UOF[up] + 0
                        uap = uidx - int(uidx / 100000) * 100000
                        if (uap >= 10000) continue             # App-class uid computed on the fly, no name-table lookup
                        if (unm ~ /^[0-9]+$/) continue         # Digits only -> hand off to ls -ld / passwd
                        if (unm ~ /^u[0-9]+_[ai][0-9]+$/) continue
                        UN[uap] = unm
                    }
                    close(cmd)
# USER name source 2: uids not covered by ps are filled from the owner of ls -ld /proc/<pid>.
                    _miss2 = 0
                    for (uap in NEED) if (!(uap in UN)) _miss2 = 1
                    if (_miss2) {
                        cmd = "ls -ld"
                        for (uap in NEED) cmd = cmd " /proc/" NEED[uap]
                        cmd = cmd " 2>/dev/null"
                        while ((cmd | getline unl) > 0) {
                            nk = split(unl, una, /[ \t]+/)
                            if (nk < 3) continue
                            unm = una[3]                       # Field 3 = owner name
                            path = una[nk]                     # Last field = /proc/<pid>
                            sub(/^.*\//, "", path)
                            up = path + 0
                            if (!(up in UOF)) continue
                            uidx = UOF[up] + 0
                            uap = uidx - int(uidx / 100000) * 100000
                            if (uap >= 10000) continue
                            if (unm == "" || unm == "?" || unm ~ /^[0-9]+$/) continue
                            if (unm ~ /^u[0-9]+_[ai][0-9]+$/) continue
                            if (!(uap in UN)) UN[uap] = unm
                        }
                        close(cmd)
                    }
# USER name source 3: walk 6 passwd paths to fill in vendor/system/odm partition names.
                    cmd = "{ for f in /etc/passwd /system/etc/passwd /vendor/etc/passwd " \
                          "/odm/etc/passwd /product/etc/passwd /system_ext/etc/passwd; do " \
                          "[ -r \"$f\" ] || continue; " \
                          "while IFS=: read -r n pw i g r || [ -n \"$n\" ]; do " \
                          "case \"$i\" in " \
                          "''|*[!0-9]*) : ;; " \
                          "*) printf '%s\\t%s\\n' \"$i\" \"$n\" ;; " \
                          "esac; " \
                          "n=\"\"; pw=\"\"; i=\"\"; g=\"\"; r=\"\"; " \
                          "done < \"$f\"; done; } 2>/dev/null"
                    while ((cmd | getline unl) > 0) {
                        z = index(unl, "\t")
                        if (z < 2) continue
                        uap = substr(unl, 1, z - 1) + 0; unm = substr(unl, z + 1)
                        if (unm == "") continue
                        if (unm ~ /^(vendor|system|odm|product|system_ext|oem)_/) UN[uap] = unm
                        else if (!(uap in UN)) UN[uap] = unm
                    }
                    close(cmd)
                    if (uidmap != "") {
                        for (uap in UN) printf "%s\t%s\n", uap, UN[uap] > uidmap
                        close(uidmap)
                    }
                }
            }

# NAME main path: one cat (at most 20 cmdlines + 20 sentinel files) + one toybox
#   tr, reducing 20 per-PID tr forks to 3 (sh / cat / tr). SET1 lists 32 \ooo
#   bytes individually (0x00..0x1f), SET2 is the same length: \000->\001 as the argv boundary,
#   the other control characters -> '?'; awk takes the whole stream with one cmd|getline, splits it
#   into tn records by \001\177\001, and hands each to args_strip() to restore the full argument string (no length truncation).
# NAME fallback: when the sentinel cannot be created, record count ≠ tn+1, getline fails, or sepfile is empty,
#   automatically take the old per-PID tr path, then the two-tier proc_arg0() / [comm] fallback;
#   only then is fit(..., name_max) used, so even extreme cases do not lose the command line.
            if (tn > 0) {
                nm_ok = 0
                if (sepfile != "") {
                    cmd = "cat"
                    for (k = 1; k <= tn; k++) {
                        split(tl[k], v, SUBSEP)
                        cmd = cmd " /proc/" (v[1] + 0) "/cmdline " sepfile
                    }
                    cmd = cmd " 2>/dev/null | tr '\\000\\001\\002\\003\\004\\005\\006\\007\\010\\011\\012\\013\\014\\015\\016\\017\\020\\021\\022\\023\\024\\025\\026\\027\\030\\031\\032\\033\\034\\035\\036\\037' '\\001???????????????????????????????'"
                    s = ""
                    if ((cmd | getline s) > 0) {
                        nr = split(s, rec, /\001\177\001/)
                        if (nr == tn + 1) {
                            for (k = 1; k <= tn; k++) {
                                split(tl[k], v, SUBSEP)
                                t = rec[k]
                                sub(/^\001+/, "", t)
                                full[v[1] + 0] = args_strip(t)
                            }
                            nm_ok = 1
                        }
                    }
                    close(cmd)
                }
                if (!nm_ok) {
                    cmd = "for p in"
                    for (k = 1; k <= tn; k++) {
                        split(tl[k], v, SUBSEP)
                        cmd = cmd " " (v[1] + 0)
                    }
                    cmd = cmd "; do printf '%s ' \"$p\"; tr '\\000\\001\\002\\003\\004\\005\\006\\007\\010\\011\\012\\013\\014\\015\\016\\017\\020\\021\\022\\023\\024\\025\\026\\027\\030\\031\\032\\033\\034\\035\\036\\037' '\\001???????????????????????????????' < /proc/$p/cmdline; printf '\\n'; done 2>/dev/null"
                    while ((cmd | getline cl) > 0) {
                        z = index(cl, " ")
                        if (z > 1)
                            full[substr(cl, 1, z - 1) + 0] = args_strip(substr(cl, z + 1))
                    }
                    close(cmd)
                }
            }

# Assemble row by row: cmdline first, then proc_arg0 if empty, then [comm] fallback with a counter.
            for (k = 1; k <= tn; k++) {
                split(tl[k], v, SUBSEP)
                pid = v[1] + 0; cpu = v[2] + 0; mem = v[3] + 0
                fall = v[4]; row_red = v[5] + 0
                r_cpu = v[6] + 0; r_mem = v[7] + 0; r_score = v[8] + 0
                state = v[9]
                if (state == "R") n_r++

                nm = full[pid]
                if (nm == "") nm = fit(args_strip(proc_arg0(pid)), name_max)
                if (nm == "") { nm = "[" fit(fall, name_max - 2) "]"; arg0_fall++ }
                else arg0_hit++
                usr = fit(uid_name(UOF[pid]), user_w)

                pid_s   = sprintf("%-" a_pid "d", pid)
                usr_s   = sprintf("%-" a_user "s", usr)
                cpu_s   = sprintf("%" a_cpu ".2f", cpu)
                mem_s   = sprintf("%" a_mem ".2f", mem)
                score_s = sprintf("%-" a_score "s", sprintf("%.2f", bs[k]))
                nm_s    = nm

# Coloring: red turns all 6 fields of the row red; otherwise only the matching column is yellow by frame-over-frame change; R-state NAME gets a '>' in reverse video.
                if (row_red) {
                    pid_s   = RED pid_s RST
                    usr_s   = RED usr_s RST
                    cpu_s   = RED cpu_s RST
                    mem_s   = RED mem_s RST
                    score_s = RED score_s RST
                    nm_s    = RED nm_s RST
                } else {
                    if (r_cpu)   cpu_s   = YEL cpu_s RST
                    if (r_mem)   mem_s   = YEL mem_s RST
                    if (r_score) score_s = YEL score_s RST
                    if (state == "R") nm_s = REV ">" nm_s RST
                }
                lines[k] = pid_s gap usr_s gap cpu_s gap mem_s gap_ms score_s gap nm_s "\n"

            }
# The @D first line reports cmdline hit / fallback row counts; Layer ② strips it and turns it into the E2 status line; then header + Top rows.
            printf "@D %d %d\n", arg0_hit, arg0_fall
            printf hfmt, "PID", "USER", "CPU", "MEM", s_head, "NAME  R:" n_r
            for (k = 1; k <= tn; k++) printf "%s", lines[k]
            close(curf)
        }
# PROCMON_ENGINE_END
AWK_EOF
fi


COLLECT=awk
_probe=$(awk 'BEGIN{f="/proc/self/stat"; if((getline l<f)>0){close(f);print "OK"}else print "NO"}' 2>/dev/null)
[ "$_probe" = "OK" ] || COLLECT=shell
if [ "$COLLECT" = awk ]; then
    _warm D5 'Collection channel' OK 'awk getline fast path (main-loop glob+getline)'
else
    printf 'PROCMON collection mode shell (awk getline unavailable, degraded; extra time absorbed by the GO lead, frame period unchanged)\n' >&2
    _warm D5 'Collection channel' Degraded 'awk getline unavailable, switched to shell per-process collection'
    _warm_why Limited 'Collection speed' 'Collection time rises, absorbed adaptively by the GO lead via proc; frame period still dictated by M absolute grid'
fi

# [Collection degradation] When the awk getline fast path is unavailable, use shell to read stat files one by one and
#   join lines with TAB; slower, but CPU/MEM/NAME definitions are exactly the same as the fast path.
_shell_collect() {
    for _pf in /proc/[0-9]*/stat; do
        _pd=${_pf%/stat}; _pid=${_pd##*/}
        case "$_pid" in ''|*[!0-9]*) continue ;; esac
        IFS= read -r _sl 2>/dev/null < "$_pf" || continue
        printf '%s\t%s\n' "$_pf" "$_sl"
    done
}

# [NI recheck] Layers ① and ② each hold a byte-identical implementation: set NI=-20 only for normal
#   processes in this process group, skip real-time scheduled ones; recheck every round, stay silent while the status signature is unchanged.




# Layer ② startup priority recheck: Layer ① already printed its normal confirmation, so only one silent recheck here.

# Per-round priority recheck: silent while the signature is unchanged, pull back immediately on degradation.
# [D6~D8] Count readable /proc/PID/stat, report uid, collection mode, NCPU, CLK, memory and dir.
_ruid=$(id -u 2>/dev/null)
set +f
set -- /proc/[0-9]*/stat
_pn=$#
if [ "$_pn" -eq 0 ]; then
    printf 'PROCMON warning: not a single process readable, the current shell identity may not be shell(2000)\n'
    _warm D6 'Process readability' Failed 'Not a single process readable'
    _warm_why Fatal 'Collected data' 'No process rows this frame; check whether the current shell identity is shell(2000)'
else
    _warm D6 'Process readability' OK "Readable /proc/PID/stat=$_pn"
fi

_nice20_group 1          # Layer ① already printed its normal confirmation, silent here
if [ "${_n20_bad:-0}" -eq 0 ]; then
    _warm D7 'Remote priority' OK "${_n20_tot:-0} normal processes in this group at NI=-20 (${_n20_rt:-0} real-time skipped)"
else
    _warm D7 'Remote priority' Degraded "${_n20_bad}/${_n20_tot} normal processes not at -20"
    _warm_why Limited 'Scheduling priority' 'renice may be restricted; each round rechecks and pulls back immediately, collection/layout/period unchanged'
fi
_warm D8 'Ready scale' OK "uid=$_ruid mode=$COLLECT P=$_pn Top=$TOPN NCPU=$NCPU CLK=$CLK Mem=${MEMTOTAL}KB dir=$TMPD"

# [D9 clock time source] Priority date +%s%6N (1us) -> +%s%3N (1ms) ->
#   /proc/uptime (10ms). Validity is judged by the real reading length; CLK_SRC / CLK_N
#   decide how _ck_now trims. If all three are absent the later rc=71 terminates the session.
_ck_probe=$(date +%s%6N 2>/dev/null)
case "$_ck_probe" in
    ''|*[!0-9]*) : ;;
    *) [ ${#_ck_probe} -eq 16 ] && CLK_SRC=date6 ;;
esac
if [ -z "$CLK_SRC" ]; then
    CLK_N=3
    _ck_probe=$(date +%s%3N 2>/dev/null)
    case "$_ck_probe" in
        ''|*[!0-9]*) : ;;
        *) [ ${#_ck_probe} -eq 13 ] && CLK_SRC=date3 ;;
    esac
fi
if [ -z "$CLK_SRC" ]; then
    if read -r _ck_u _ck_r 2>/dev/null < /proc/uptime; then CLK_SRC=uptime; fi
fi
case "$CLK_SRC" in
    date6)  _warm D9 'Clock time source' OK 'toybox date +%s%6N, 1us resolution (CLOCK_REALTIME)' ;;
    date3)  _warm D9 'Clock time source' Degraded 'date +%s%3N, 1ms resolution'
            _warm_why Limited 'Clock time source' 'Microsecond source unavailable; measured frame interval σ≈3.2ms, mean phase error ≈1.5ms, comparable to the 1us source' ;;
    uptime) _warm D9 'Clock time source' Degraded '/proc/uptime, 10ms granularity (fractional digits normalized by length)'
            _warm_why Limited 'Clock time source' 'No %N time source; measured frame interval σ≈7.6ms (1us source 3.3ms), mean phase error ≈2.3ms, peak 10ms' ;;
    *)      _warm D9 'Clock time source' Failed 'No usable microsecond/millisecond time source'
            _warm_why Fatal 'Clock time source' 'External clock has no time source, monitoring loop not entered' ;;
esac
# [D10 sampling time source] Actually read /proc/uptime once and report the CPU Δt granularity by its fractional digits;
#   if unreadable, degrade and explain "Δt permanently uses dt_fb, frame instants unaffected".
_su=""
if read -r _su _su_rest 2>/dev/null < /proc/uptime; then
    _su_f=${_su#*.}; [ "$_su_f" = "$_su" ] && _su_f=""
    case "$_su_f" in ''|*[!0-9]*) _su_f=0 ;; esac
    case ${#_su_f} in
        0|1|2) _su_desc='10ms' ;;
        3)     _su_desc='1ms' ;;
        *)     _su_desc="10^-${#_su_f}s" ;;
    esac
    _warm D10 'Sampling time source' OK "/proc/uptime readable, CPU Δt granularity ${_su_desc}; dt_fb=${_DT_FB}s (first frame / out of range), decoupled from frame instants"
else
    _warm D10 'Sampling time source' Degraded '/proc/uptime unreadable'
    _warm_why Limited 'Sampling time source' 'CPU frame-over-frame Δt permanently uses the dt_fb constant; CPU numbers no longer reflect the measured interval, frame instants unaffected'
fi
# [Hard precondition gate] If any of time source / fine-grained wait / writable mailbox directory is unmet,
#   D11 Failed + Fatal why + exit 71, never enter the monitoring loop, zero frames printed; no other
#   period mechanism substitutes for it. Mailboxes are plain files, no mknod: a real probe writes one INIT and
#   replaces it atomically via .tmp+mv, reads it back to verify, so devices where /sdcard FUSE and SELinux deny fifo_file:
#   create pass too (this is exactly why the mailboxes were switched to plain files).
if [ -z "$CLK_SRC" ] || [ "$_SLEEP_FRAC" -ne 1 ]; then
    _warm D11 'External module' Failed 'Clock preconditions unmet, M not started (no time source / no fine-grained wait)'
    _warm_why Fatal 'External module' 'This device cannot provide 0.5s frame output; no fallback to any other period mechanism'
    _clear
    exit "$CLK_NOSRC_RC"
fi
_clk_cleanup
if ! _mbx_send "$CLK_CMD" 0 INIT probe || \
   ! read -r _mb_pseq _mb_ptok _mb_prest 2>/dev/null < "$CLK_CMD" || \
   [ "$_mb_pseq" != 0 ] || [ "$_mb_ptok" != INIT ] || \
   ! : > "$CLK_ACK" 2>/dev/null; then
    _warm D11 'External module' Failed "CMD/ACK mailboxes unwritable (regular files): $TMPD"
    _warm_why Fatal 'External module' 'Mailboxes need to write .tmp and mv in that dir; this device cannot provide 0.5s frame output; no fallback to any other period mechanism'
    _clear
    exit "$CLK_NOSRC_RC"
fi
rm -f "$CLK_CMD" 2>/dev/null      # Consume the probe so W starts waiting from "no message"
# [D11~D13] Start M, report the five-message mailbox handshake, grid period, r̂ dead zone and GO lead range.
( _ck_monitor ) &
CLK_PID=$!
_warm D11 'External module' OK "M started pid=$CLK_PID, independent clock domain (same device, shared CLOCK_REALTIME); CMD/ACK plain-file mailboxes $TMPD (no mknod needed)"
_warm D12 'Clock sync' OK 'Five-message mailbox handshake: GO/ACK/READY/PAINTGO/DONE (seq dedup + token/frame-number/payload checks), all 4 timestamps reported'
_warm D13 'Frame phase' OK "Output grid ${ITV_US}us, initial r̂=${CLK_L}us, dead zone ${CLK_DEAD}us, GO lead ${CLK_LEAD_MIN}~${CLK_LEAD_MAX}us adaptive; 1ms fine poll before PAINTGO"

# [W / main loop] All frame instants are decided by M: wait for GO at round start, report READY and wait for
#   PAINTGO mid-round, report DONE at round end. This loop does not compute the next frame or chase missed deadlines;
#   waiting is done by _mbx_wait's "coarse sleep + fine poll", not by sleeping one period on its own.
_ck_cseq=0
_ck_aseq=0
_ck_go_at=""
while :; do
# Round start: wait for GO to get t_emit / Tn / this frame's r̂, stamp t_recv immediately and reply ACK.
#   The first frame has no coarse-sleep target; afterwards estimate GO's earliest instant from the previous frame's Tn (lead upper bound) and
#   coarse-sleep GUARD early, then 5ms coarse poll. GO receive latency never enters the phase, absorbed by the collection lead.
    _mbx_wait "$CLK_CMD" GO "$_ck_cseq" "$_ck_go_at" "$CLK_POLL_GO" "$CLK_MAX_GO" 0 \
        || { _clk_abort "GO read failed ($_MBX_ERR)"; break; }
    _ck_cseq=$_MBX_SEQ
    set -f; set -- $_MBX_REST; set +f
    _ck_emit=$1; _ck_Tn=$2; _ck_l=$3
    case "$_ck_emit$_ck_Tn$_ck_l" in ''|*[!0-9]*) _clk_abort 'GO payload non-numeric'; break ;; esac
    _ck_now || { _clk_abort 'Receive timestamp failed (time source unavailable)'; break; }
    _ck_recv=$_US
    _ck_aseq=$(( _ck_aseq + 1 ))
    _mbx_send "$CLK_ACK" "$_ck_aseq" ACK "$_ck_recv" "$_ck_Tn" \
        || { _clk_abort 'ACK reply failed (mailbox unwritable)'; break; }
    _round=$((_round + 1))
# Take an anomaly-summary snapshot at round start (independent of whether OUT is empty), set _WARM_SHOWN /
#   _E_SHOWN; replay and group E are deferred to the frame that actually clears the screen first, so a failed first frame loses nothing.
    if [ "$_round" -eq 1 ]; then
        _WARM_SNAP="${_WARM_ANOM:-}"
        _WARM_N_SNAP="${_WARM_N:-0}"
        _WARM_SHOWN=0
        _E_SHOWN=0
        _l1f="$TMPD_PREF/procmon_l1_anom.txt"
        _L1_N=0
        if [ -s "$_l1f" ]; then
            while IFS= read -r _l1l || [ -n "$_l1l" ]; do
                case "$_l1l" in '  ['*) _L1_N=$(( _L1_N + 1 )) ;; esac
            done < "$_l1f"
        fi
    fi
    _E_READY=0
    # [nice recheck throttling] Mandatory on the first frame, then once every 10 frames (5s); when a process
    #   is found not at -20, only 2 consecutive frames of rechecks are added (bounded, so a long-term renice
    #   restriction never degrades into a full /proc scan every frame). _n20_scan walks all of /proc, the most expensive repeated action of a frame.
    _n20_frame=$(( ${_n20_frame:-0} + 1 ))
    if [ $(( _n20_frame % 10 )) -eq 1 ] || [ "${_n20_extra:-0}" -gt 0 ]; then
        _n20_tick
        if [ "${_n20_extra:-0}" -gt 0 ]; then
            _n20_extra=$(( _n20_extra - 1 ))
        elif [ "${_n20_bad:-0}" -gt 0 ]; then
            _n20_extra=2
        fi
    fi
    _up_now=""
    read -r _up_now _up_rest 2>/dev/null < /proc/uptime || _up_now=""
    if [ $((_round % 2)) -eq 1 ]; then
        PREV_FILE="$F_B"; CUR_FILE="$F_A"
    else
        PREV_FILE="$F_A"; CUR_FILE="$F_B"
    fi
# One collection per round: glob /proc/[0-9]*/stat and hand it to Layer ③ awk; the double buffers
#   PREV_FILE / CUR_FILE alternate per frame; a non-zero awk rc is diagnosed inside the command substitution to
#   stderr, so status is never mixed into OUT content.
    OUT=$(
        if [ "$COLLECT" = awk ]; then
            printf '%s\n' /proc/[0-9]*/stat
        else
            _shell_collect
        fi |
        awk -f "$F_PROG" \
            -v mode="$COLLECT" -v pagesz="$PAGESZ" \
            -v first="$FIRST" -v user_w="$USER_W" \
            -v tab="$TAB" \
            -v prevf="$PREV_FILE" -v curf="$CUR_FILE" \
            -v up_c="$_up_now" -v up_p="$PREV_UP" -v dt_fb="$_DT_FB" \
            -v clk="$CLK" -v ncpu="$NCPU" -v memtotal="$MEMTOTAL" \
            -v interval="$INTERVAL" \
            -v ext_cpu="$EXT_CPU" -v ext_mem="$EXT_MEM" \
            -v rel_pct="$REL_PCT" \
            -v warn_cpu="$WARN_CPU" -v warn_mem="$WARN_MEM" \
            -v topn="$TOPN" \
            -v name_max="$NAME_MAX" -v sepfile="$TSEP" -v uidmap="$UIDMAPF" 2>/dev/null
        _awk_rc=$?
        if [ "$_awk_rc" -ne 0 ]; then
            printf '  [E1] First-frame compute: Failed  awk rc=%d\n        └ [Fatal | on This frame: keeping the previous frame; 0=normal 127=command missing 2=syntax error 141=SIGPIPE]\n' \
                "$_awk_rc" >&2
        fi
    )

# Strip the @D diagnostic first line (pure parameter expansion, zero fork) and take hit/fallback counts for E2.
    _d_fall=0
    _d_hit=0
    _diag=${OUT%%"$NL"*}
    _diag=${_diag%"$CR"}
    case "$_diag" in
        '@D '*)
            OUT=${OUT#*"$NL"}
            _d_rest=${_diag#@D }
            _d_hit=${_d_rest%% *}
            _d_fall=${_d_rest##* }
            case "$_d_fall" in ''|*[!0-9]*) _d_fall=0 ;; esac
            ;;
    esac

# Mid-round: OUT is in hand but never written to the screen first - reply READY (t_ready), then wait for M's
#   PAINTGO written at Tn-r̂. W uses this frame's r̂ carried by GO to sleep straight to Tn-r̂+3ms
#   (after M finishes writing), then takes it on the first read after waking; the 1ms sleep poll only covers occasional late writes.
#   All collection-time jitter is absorbed by this wait and never propagates to t_paint.
    _ck_now || { _clk_abort 'READY timestamp failed (time source unavailable)'; break; }
    _ck_aseq=$(( _ck_aseq + 1 ))
    _mbx_send "$CLK_ACK" "$_ck_aseq" READY "$_US" \
        || { _clk_abort 'READY reply failed (mailbox unwritable)'; break; }
    # No longer polling 20ms early: after arriving precisely at Tn-r̂, M still needs _ck_now + mv (about 1~3ms),
    #   so W sleeps straight to Tn-r̂+CLK_PG_LATE and gets PAINTGO on the first read after waking;
    #   polling only covers frames where M writes late. This removes sleep-poll jitter from propagating to t_paint.
    _ck_pg_at=$(( _ck_Tn - _ck_l + CLK_PG_LATE ))
    [ "$_ck_pg_at" -lt 0 ] && _ck_pg_at=$(( _ck_pg_at + 1000000000 ))
    _mbx_wait "$CLK_CMD" PAINTGO "$_ck_cseq" "$_ck_pg_at" "$CLK_POLL_FINE" "$CLK_MAX_PG" 0 \
        || { _clk_abort "PAINTGO read failed ($_MBX_ERR)"; break; }
    _ck_cseq=$_MBX_SEQ

# Frame output: if OUT is empty keep the previous frame and print E3 Degraded; with output, clear the screen, print
#   E1~E4 on the first frame, give one anomaly-count line before the table, then write the header + Top rows.
    if [ -z "$OUT" ]; then
        printf '\rPROCMON no output this round, keeping the previous frame (see awk rc above)                    \r'
        _warm E3 'Frame output' Degraded 'No awk output this round'
        _warm_why Limited 'This frame' 'Keep the previous frame, do not blank the screen; the next frame still refreshes on the external clock'
    else
        printf '\033[H\033[J'
        _E_READY=1
        if [ "${_WARM_SHOWN:-0}" -eq 0 ] && \
           { [ -n "${_WARM_SNAP:-}" ] || [ -s "$_l1f" ]; }; then
            printf '  [!] Startup-phase anomalies: remote %s items + local %s items (severity and impact target included), listed below this frame output\n' \
                "$_WARM_N_SNAP" "$_L1_N"
        fi
        if [ "${_E_SHOWN:-0}" -eq 0 ]; then
            _warm_grp 'E First frame'
            _warm E1 'First-frame compute' OK "awk invoked, P=$_pn Top=$TOPN"
            if [ "$_d_fall" -gt 0 ]; then
                _warm E2 'Name source' Degraded "$_d_fall rows fell back to [comm] ($_d_hit rows got a full command line)"
                _warm_why Limited 'NAME completeness' 'Kernel threads / zombies have empty cmdlines; the fallback is capped at 15 chars by the kernel; other rows are still displayed without limit'
            else
                _warm E2 'Name source' OK 'All rows from cmdline (ARGS rule, displayed without limit)'
            fi
            _warm E3 'Frame output' OK 'This frame has output, screen cleared and header + Top rows redrawn'
            _warm E4 'Output instant' OK "External clock PAINTGO commands output (1ms mailbox fine poll), target ${INTERVAL}s, 4-timestamp closed loop ($CLK_SRC time source)"
            _E_SHOWN=1
        fi
        printf '%s\n' "$OUT"
    fi
# After the table, replay the full startup-phase anomaly text line by line (remote snapshot + Layer ① cross-layer text),
#   once on the first screen clear when it has not been replayed yet; the two sections are independent, either being empty does not affect the other.
    if [ "${_E_READY:-0}" -eq 1 ] && [ "${_WARM_SHOWN:-0}" -eq 0 ]; then
        if [ -n "${_WARM_SNAP:-}" ]; then
            _warm_grp 'Anomaly summary (remote startup phase, preserved across the first screen clear)'
            printf '%s' "$_WARM_SNAP"
        fi
        if [ -s "$_l1f" ]; then
            _warm_grp 'Anomaly summary (local startup phase, passed by Layer ①)'
            while IFS= read -r _l1l || [ -n "$_l1l" ]; do
                printf '%s\n' "$_l1l"
            done < "$_l1f"
        fi
        _WARM_SHOWN=1
    fi
# Round end: stamp t_paint and reply DONE once the whole frame is written; then read M's WARN.
#   M writes only fixed warning categories, and here dual dedup by "category changed + at most 2 per session"
#   keeps alternating categories from printing E4 Degraded + why every frame.
    _ck_now || { _clk_abort 'DONE timestamp failed (time source unavailable)'; break; }
    _ck_paint=$_US
    _ck_aseq=$(( _ck_aseq + 1 ))
    _mbx_send "$CLK_ACK" "$_ck_aseq" DONE "$_ck_paint" "$_ck_recv" \
        || { _clk_abort 'DONE reply failed (mailbox unwritable)'; break; }
# Next frame's GO coarse-sleep target: lead adapts within [MIN,MAX]; start 5ms coarse polling GUARD
#   before the earliest possible instant; if GO is later than estimated, keep polling - no miss and no early release.
    _ck_go_at=$(( (_ck_Tn + ITV_US - CLK_LEAD_MAX - CLK_MBX_GUARD) % 1000000000 ))
    [ "$_ck_go_at" -lt 0 ] && _ck_go_at=$(( _ck_go_at + 1000000000 ))
        _ck_wline=""
        if [ -s "$CLK_WARN" ]; then
            read -r _ck_wline 2>/dev/null < "$CLK_WARN" || \
                read -r _ck_wline 2>/dev/null < "$CLK_WARN"
        fi
        if [ -n "$_ck_wline" ] && [ "$_ck_wline" != "${_ck_last_warn:-}" ] \
           && [ "${_E4_N:-0}" -lt 2 ]; then
            _warm E4 'Output instant' Degraded "$_ck_wline"
            _warm_why Limited 'Frame phase' 'Pulled back by first-order prediction or held on the absolute grid; this frame phase is affected'
            _ck_last_warn=$_ck_wline
            _E4_N=$(( ${_E4_N:-0} + 1 ))
        fi
    FIRST=0
    PREV_UP="$_up_now"
done
# Session end: clean baselines, terminate M, clear clock files by PID. A broken handshake uses
#   exit 70 so Layer ① prints "monitoring interrupted"; a user signal takes the trap's exit 0.
_clear
[ "${_clk_broken:-0}" -eq 1 ] && exit "$CLK_ABORT_RC"
# PROCMON_ENGINE_END
REMOTE_EOF
)
# [Build: param block + mirror block spliced in one pass] No more 21 placeholders, no more sed
#   expressions and dual string-replacement paths. PARAM_BLOCK writes Layer ①'s 21 constants as
#   assignment lines at the head of Layer ②; MIRROR_SRC is the single source for the 9 function groups (Layer ① already eval'd it).
#   The block-slot marker occupies its own line and is replaced by pure parameter expansion - zero loops, zero forks, zero escaping dependencies.
_build_param_block() {
    _pb="INTERVAL=$INTERVAL"
    _pb="$_pb
EXT_CPU=$EXT_CPU"
    for _pb_k in EXT_MEM WARN_CPU WARN_MEM REL_PCT TOPN NAME_MAX USER_W ENGINE_VER \
                 ITV_US CLK_L0 CLK_DEAD CLK_GUARD CLK_ABORT_RC CLK_NOSRC_RC \
                 CLK_JUMP_US CLK_LEAD_MIN CLK_LEAD_MAX CLK_LEAD_MARGIN; do
        eval "_pb_v=\$$_pb_k"
        _pb="$_pb
$_pb_k=$_pb_v"
    done
    _pb="$_pb
TMPD_PREF='$_EP_SQ'"
    printf '%s\n' "$_pb"
}
_insert_block() {
    _ib_s=$1; _ib_pat=$2; _ib_block=$3
    case "$_ib_s" in
        *"$_ib_pat"*)
            printf '%s' "${_ib_s%%$_ib_pat*}${_ib_block}${_ib_s#*$_ib_pat}" ;;
        *) printf '%s' "$_ib_s" ;;
    esac
}
    _esc_paths 1
    _pb_txt=$(_build_param_block)
    REMOTE=$(_insert_block "$REMOTE" '# PROCMON_BLOCK_SLOT' \
        "$(printf '%s\n' "$_pb_txt" "$MIRROR_SRC")")
    _has_sed=0
    _tool_ok sed && _has_sed=1

# The two regexes are only used to "match" heredoc anchor lines, not byte-identical to the anchor lines themselves.
    _AWK_BEGIN_RE="^cat <<'AWK_EOF'"
    _AWK_END_RE='^AWK_EOF$'
    if [ "$_has_sed" -eq 1 ]; then
        _ed=${ENGINE_DIR:-$SELF_DIR}
        [ -d "$_ed" ] && ( {
            printf '# PROCMON_ENGINE_VER=%s\n' "$ENGINE_VER"
            printf '%s\n' "$REMOTE" | \
                sed -n "/$_AWK_BEGIN_RE/,/$_AWK_END_RE/p" | sed '1d;$d'
        } > "$_ed/procmon_engine.awk" ) 2>/dev/null
    fi
}

# Resident engine integrity: first line `# PROCMON_ENGINE_VER=N`, last-line sentinel, line count >100.
_engine_intact() {
    _EI_OK=0
    [ -f "$1" ] || return 0
    IFS= read -r _ei_v 2>/dev/null < "$1" || _ei_v=""
    [ "$_ei_v" = "# PROCMON_ENGINE_VER=$2" ] || return 0
    _ei_n=0; _ei_last=""
    while IFS= read -r _ei_l; do _ei_n=$((_ei_n+1)); _ei_last=$_ei_l; done < "$1"
    [ "$_ei_last" = "# PROCMON_ENGINE_END" ] && [ "$_ei_n" -gt 100 ] && _EI_OK=1
    return 0
}
# Engine on disk: fall back step by step when a dir is unwritable; if all are unwritable set ENGINE_NOFILE=1 and
#   feed the remote via stdin directly; write both carriers procmon_remote.sh and procmon_engine.awk,
#   with the first-line version stamp generated by printf.
_ensure_engine() {
    ENGINE_NOFILE=0
    ENGINE_DIR=""
    for _ee_d in "$SELF_DIR" /data/local/tmp /sdcard/Download "$PWD" /tmp; do
        [ -d "$_ee_d" ] || continue
        _ee_probe="$_ee_d/.procmon_probe.$$"
        ( : > "$_ee_probe" ) 2>/dev/null || continue
        rm -f "$_ee_probe" 2>/dev/null
        ENGINE_DIR=$_ee_d
        break
    done
    if [ -n "$ENGINE_DIR" ]; then
        if [ "$ENGINE_DIR" = "$SELF_DIR" ]; then
            _warm C1 'Engine dir' OK "$ENGINE_DIR writable"
        else
            _warm C1 'Engine dir' Degraded "Script dir unwritable, using $ENGINE_DIR instead"
            _warm_why Harmless 'Engine location' 'Only the on-disk location changes; both the file method and the stdin fallback point to the same writable dir'
        fi
    else
        ENGINE_DIR=$SELF_DIR
        _warm C1 'Engine dir' Degraded 'All candidate dirs unwritable'
        _warm_why Limited 'Engine location' 'An intact existing engine can still be reused; when a rebuild is needed C4 feeds it via stdin'
    fi
    _ee_main="$ENGINE_DIR/procmon_remote.sh"
    _ee_awk="$ENGINE_DIR/procmon_engine.awk"
    _engine_intact "$_ee_main" "$ENGINE_VER"; _ee_ok=$_EI_OK
    if [ "$_ee_ok" -eq 1 ] && [ -f "$_ee_awk" ]; then
        _engine_intact "$_ee_awk" "$ENGINE_VER"; _ee_ok=$_EI_OK
    fi
    if [ "$_ee_ok" -eq 1 ]; then
        _warm C2 'Engine integrity' OK "Version $ENGINE_VER triple check passed (first-line stamp / last-line sentinel / line count), reusing"
    else
        _warm C2 'Engine integrity' Repaired "Version $ENGINE_VER mismatch or half-written, rebuilding main script + pre-extracting .awk"
        _warm_why Harmless 'Startup time' 'Rebuild = one splice of the param block and mirror block; when sed is available it also pre-extracts .awk, then reused every round'
        build_remote
        ( {
            printf '# PROCMON_ENGINE_VER=%s\n' "$ENGINE_VER"
            printf '%s\n' "$REMOTE"
        } > "$_ee_main" ) 2>/dev/null
        chmod 666 "$_ee_main" 2>/dev/null
        # [Unit idempotency] Re-validate immediately after a rebuild: _EI_OK / _ee_ok uniformly reflect "whether the
        #   engine is intact at the end of this run", no longer leaking transient values from the check; repeated calls converge.
        _engine_intact "$_ee_main" "$ENGINE_VER"; _ee_ok=$_EI_OK
        if [ ! -s "$_ee_main" ]; then
            ENGINE_NOFILE=1
            printf "${YEL_PRI}PROCMON notice: no directory is writable, the engine is fed via stdin instead${RST_PRI}\n" >&2
            _warm C2 'Engine integrity' Degraded 'Main script cannot be written, feeding via stdin instead'
            _warm_why Limited 'Push channel' 'REMOTE is re-fed every session with no on-disk reuse; the script logic is byte-identical'
        fi
    fi
    _EI_OK=$_ee_ok
}

_EP_SQ=""
ENGINE_DIR=""             # Actual engine on-disk dir, falls back automatically when SELF_DIR is unwritable
ENGINE_NOFILE=0           # Feed the remote via stdin directly when all dirs are unwritable
# A single quote in the remote path is escaped into the '\'' sequence, the target dir is unchanged; _EP_SQ feeds PARAM_BLOCK.
_esc_paths() {
    _ep_quiet=${1:-0}        # 1 = internal build_remote call, do not print a duplicate status line
    case "${ENGINE_DIR:-$SELF_DIR}" in
        *"'"*)
            _EP_SQ=$(_strrep "${ENGINE_DIR:-$SELF_DIR}" "'" "'\\''")
            if [ "$_ep_quiet" -eq 0 ]; then
                _warm C3 'Path escaping' Degraded "Dir contains a single quote, escaped (${ENGINE_DIR:-$SELF_DIR})"
                _warm_why Harmless 'Path representation' 'A single quote in a single-quoted context becomes an escape sequence; the target dir is unchanged'
            fi
            printf "${YEL_PRI}PROCMON notice: the script dir contains a single quote, path escaped automatically${RST_PRI}\n" >&2 ;;
        *)
            _EP_SQ=${ENGINE_DIR:-$SELF_DIR}
            [ "$_ep_quiet" -eq 0 ] && _warm C3 'Path escaping' OK 'No escaping needed' ;;
    esac
}

# Pure parameter-expansion string replacement; used by _esc_paths when escaping single quotes.
_strrep() {
    _sr_rest=$1; _sr_pat=$2; _sr_val=$3; _sr_out=
    while :; do
        case "$_sr_rest" in
            *"$_sr_pat"*)
                _sr_out="${_sr_out}${_sr_rest%%$_sr_pat*}$_sr_val"
                _sr_rest=${_sr_rest#*$_sr_pat}
                ;;
            *)
                _sr_out="${_sr_out}${_sr_rest}"
                break ;;
        esac
    done
    printf '%s' "$_sr_out"
}


# [Layer ① cross-layer anomaly channel] Write the full text of this round's A~C non-OK cards into the engine dir,
#   replayed alongside the remote snapshot on Layer ②'s first clear. Skip silently when the dir is unwritable (Layer ② still replays only the remote section).
_write_l1_anom() {
    [ -n "${ENGINE_DIR:-}" ] || return 0
    _la_f="$ENGINE_DIR/procmon_l1_anom.txt"
    if [ -n "${_WARM_ANOM:-}" ]; then
        ( printf '%s' "$_WARM_ANOM" > "$_la_f" ) 2>/dev/null || return 0
    else
        ( : > "$_la_f" ) 2>/dev/null || return 0
    fi
    chmod 666 "$_la_f" 2>/dev/null
    return 0
}

# [Session execution / wireless path] Write Layer ① anomaly file -> push engine -> run Layer ② via adb shell
#   -> record MON_RC.
#   129/130/131/143 are user interruptions, ending the session directly; 70 (handshake broken) and
#   71 (clock preconditions unmet) are explicitly excluded from C4's "1..127 re-feed stdin" branch;
#   only other 1..127 values re-feed stdin once as a file-push failure retry.
run_monitor() {
    printf "${GRN_PRI}Connected to %s (%s), starting monitoring... Ctrl+C to exit${RST_PRI}\n" \
        "$SERIAL" "$ANCHOR"
    _warm_grp 'C Engine push'
    _ensure_engine
    _esc_paths
    _n20_tick
    _write_l1_anom
    if [ "$ENGINE_NOFILE" -eq 1 ]; then
        _warm C4 'Push channel' OK 'REMOTE fed directly via stdin (all dirs unwritable, not persisted)'
        printf '%s\n' "$REMOTE" | "$ADB" -s "$SERIAL" shell sh -s
    else
        _warm C4 'Push channel' OK "File method sh '$_EP_SQ/procmon_remote.sh'"
        "$ADB" -s "$SERIAL" shell "sh '$_EP_SQ/procmon_remote.sh'"
    fi
    _rm_rc=$?
    MON_RC=$_rm_rc
    case "$_rm_rc" in 129|130|131|143) _bye ;; esac
    [ "$_rm_rc" -eq "$CLK_ABORT_RC" ] && { cleanup; return 0; }
    [ "$_rm_rc" -eq "$CLK_NOSRC_RC" ] && { cleanup; return 0; }
    if [ "$_rm_rc" -ne 0 ] && [ "$_rm_rc" -lt 128 ]; then
        _warm C4 'Push channel' Degraded "First push rc=$_rm_rc, re-feeding via stdin to retry"
        _warm_why Harmless 'Push channel' 'The same script switches to sh -s; logic is byte-identical'
        if [ "$ENGINE_NOFILE" -eq 1 ]; then
            printf '%s\n' "$REMOTE" | "$ADB" -s "$SERIAL" shell sh -s
        else
            printf "${YEL_PRI}File method unavailable, falling back to a stdin pipe...${RST_PRI}\n"
            "$ADB" -s "$SERIAL" shell sh -s < "$ENGINE_DIR/procmon_remote.sh"
        fi
        _rm2_rc=$?
        MON_RC=$_rm2_rc
        if [ "$_rm2_rc" -ne 0 ]; then
            printf "${YEL_PRI}PROCMON stdin fallback still failed (rc=%s), giving up this round, back to main loop to reconnect${RST_PRI}\n" \
                "$_rm2_rc"
            _warm C4 'Push channel' Failed "stdin fallback still failed (rc=$_rm2_rc)"
            _warm_why Fatal 'This monitoring round' 'Give up this round; back to main loop, auto-reconnect after sleep 1'
        fi
    fi
    cleanup
}

# [Session execution / local direct sampling] Skip wireless adb, run the same Layer ② via the su / rish prefix; rc semantics match run_monitor.
run_local_monitor() {
    printf "${GRN_PRI}Obtained shell identity via %s, skipping wireless ADB, sampling locally... Ctrl+C to exit${RST_PRI}\n" \
        "$PRIV_CMD"
    _warm_grp 'C Engine push'
    _ensure_engine
    _esc_paths
    _n20_tick
    _write_l1_anom
    if [ "$ENGINE_NOFILE" -eq 1 ]; then
        _warm C4 'Push channel' OK 'REMOTE fed directly via stdin (all dirs unwritable, not persisted)'
        printf '%s\n' "$REMOTE" | $PRIV_CMD 'sh -s'
    else
        _warm C4 'Push channel' OK "File method sh '$_EP_SQ/procmon_remote.sh'"
        $PRIV_CMD "sh '$_EP_SQ/procmon_remote.sh'"
    fi
    _lm_rc=$?
    MON_RC=$_lm_rc
    case "$_lm_rc" in 129|130|131|143) _bye ;; esac
    [ "$_lm_rc" -eq "$CLK_ABORT_RC" ] && { cleanup; return 0; }
    [ "$_lm_rc" -eq "$CLK_NOSRC_RC" ] && { cleanup; return 0; }
    if [ "$_lm_rc" -ne 0 ] && [ "$_lm_rc" -lt 128 ]; then
        _warm C4 'Push channel' Degraded "First push rc=$_lm_rc, re-feeding via stdin to retry"
        _warm_why Harmless 'Push channel' 'The same script switches to sh -s; logic is byte-identical'
        if [ "$ENGINE_NOFILE" -eq 1 ]; then
            printf '%s\n' "$REMOTE" | $PRIV_CMD 'sh -s'
        else
            $PRIV_CMD 'sh -s' < "$ENGINE_DIR/procmon_remote.sh"
        fi
        _lm2_rc=$?
        MON_RC=$_lm2_rc
        if [ "$_lm2_rc" -ne 0 ]; then
            printf "${YEL_PRI}PROCMON local stdin fallback still failed (rc=%s), giving up this round${RST_PRI}\n" \
                "$_lm2_rc"
            _warm C4 'Push channel' Failed "Local stdin fallback still failed (rc=$_lm2_rc)"
            _warm_why Fatal 'This monitoring round' 'Give up this round; back to main loop, auto-reconnect after sleep 1'
        fi
    fi
    cleanup
}




printf "${GRN_PRI}Proc.sh | Target %s | Local identity %s${RST_PRI}\n" "$IP" "$LOCAL_ID"

_WARM_ANOM=""          # Startup-group accumulation; reset by _WARM_BOOT each round, passed to Layer ② via the L1 file
_WARM_N=0
_warm_grp 'A Local startup'
_env_bad=0
for _t in timeout awk sed; do
    if _tool_ok "$_t"; then :; else
        _env_bad=$((_env_bad + 1))
        case "$_t" in
            timeout)
                _warm A1 'Tool self-check' Degraded "$_t unavailable (permission denied?)"
                _warm_why Limited 'Brute-force speed' 'Bare connect relies on a 3s breaker every 10 ports; DROP may slow it down, monitoring unaffected' ;;
            awk)
                _warm A1 'Tool self-check' Degraded "$_t unavailable (permission denied?)"
                _warm_why Harmless 'Shuffle randomness' 'Sequential sharding instead; zero omissions, zero duplicates, only the order is no longer random' ;;
            sed)
                _warm A1 'Tool self-check' Degraded "$_t unavailable (permission denied?)"
                _warm_why Harmless 'Engine build' 'sed is only used to pre-extract the awk copy; when missing, Layer ② self-builds from the embedded AWK_EOF, collection logic unchanged' ;;
            *)
                _warm A1 'Tool self-check' Degraded "$_t unavailable (permission denied?)"
                _warm_why Harmless 'Engine build' 'Unknown tool item, handled as a Harmless degradation; the status line and why contract are unchanged' ;;
        esac
    fi
done
# [Group A] Local startup status cards: tool self-check, ADB location and server, dependency repair,
#   startup verdict, local process-group priority. When adb is unavailable, switch to local direct sampling or stay in the menu per the verdict.
[ "$_env_bad" -eq 0 ] && _warm A1 'Tool self-check' OK 'timeout / awk / sed all available'

_env_start_bad=0
if resolve_adb; then
    _warm A2 'ADB location' OK "$ADB"
    if ! _tmo 8 adb start-server >/dev/null 2>&1; then
        _env_start_bad=1
        _warm A3 'ADB server' Degraded 'start-server failed or timed out'
        _warm_why Limited 'Connection' 'server not ready, connect/validation may misbehave; the script still retries every round'
    else
        _warm A3 'ADB server' OK 'start-server ready'
    fi
    if [ "$ADB_FIXED" -eq 1 ]; then
        _warm A4 'Dependency repair' Repaired "LD_LIBRARY_PATH patched automatically ($MT_LIBS)"
        _warm_why Harmless 'ADB location' 'Dynamic libraries were missing; functionally equivalent after patching'
    else
        _warm A4 'Dependency repair' OK 'No library patch needed'
    fi
    _env_note="adb ready, using wireless-debugging auto-connect flow"
else
    _warm A2 'ADB location' Failed "All candidates unusable${ADB_DIAG:+ ($ADB_DIAG)}"
    _warm_why Fatal 'Auto-connect' 'Cannot use wireless debugging; if su/rish is available switch to local direct sampling (Limited), otherwise stay in the menu waiting for a fix'
    _warm A3 'ADB server' Skipped 'No usable adb, not executed'
    _warm_why Harmless 'Connection' 'With no adb the server is not started; the A5 verdict decides whether to switch to local direct sampling'
    _warm A4 'Dependency repair' Skipped 'No usable adb, not executed'
    _warm_why Harmless 'Engine build' 'The library patch only serves adb location; with no adb it is unnecessary'
    printf "${RED_PRI}    adb      All candidates unusable${RST_PRI}\n"
    printf '%b' "$ADB_PROBE_LOG"
    case "$ADB_DIAG" in
        missing_lib)
            printf "${RED_PRI}    Diagnosis   Missing dynamic libraries (CANNOT LINK), not permissions and not W^X${RST_PRI}\n"
            printf "${YEL_PRI}    Fix        Put the .so files adb depends on into MT's lib dir:\n${RST_PRI}"
            printf "${YEL_PRI}              /data/user/0/bin.mt.plus/files/term/lib/\n${RST_PRI}"
            printf "${YEL_PRI}              libbrotlicommon.so, libbrotlidec.so, libbrotlienc.so,\n${RST_PRI}"
            printf "${YEL_PRI}              libc++_shared.so, etc. (copy the whole lib/ from the Termux package over),\n${RST_PRI}"
            printf "${YEL_PRI}              set .so mode 666. Once in place the script patches LD_LIBRARY_PATH automatically.\n${RST_PRI}"
            printf "${YEL_PRI}    Or        Switch to a statically built adb (extracted from Beetle ADB Helper), needing no .so at all;\n${RST_PRI}"
            printf "${YEL_PRI}    Or        Upgrade MT Manager to ≥ 2.18.5 and use its built-in ADB (easiest).\n${RST_PRI}"
            _env_note="adb missing dynamic libraries; the script recovers automatically once the .so files are fixed"
            ;;
        noexec)
            printf "${RED_PRI}    Diagnosis   Binary has no execute bit / sits in a noexec or W^X dir${RST_PRI}\n"
            printf "${YEL_PRI}    Fix        Put adb in .../files/term/bin/ and long-press -> Properties -> Permissions 755;\n${RST_PRI}"
            printf "${YEL_PRI}              or upgrade to MT ≥ 2.18.5 for built-in ADB; or use a static build.\n${RST_PRI}"
            _env_note="adb has no execute permission; recovers automatically once fixed"
            ;;
        *)
            printf "${YEL_PRI}    Diagnosis   No usable adb found in PATH or common dirs${RST_PRI}\n"
            printf "${YEL_PRI}    Fix        Upgrade MT to ≥ 2.18.5 (built-in ADB); or put adb in term/bin/ with mode 755;\n${RST_PRI}"
            printf "${YEL_PRI}              or export ADB_BIN=/absolute/path/to/adb and rerun.\n${RST_PRI}"
            _env_note="adb not installed; recovers automatically once fixed"
            ;;
    esac
    if resolve_priv; then
        printf "${GRN_PRI}    Degraded    %s available, can sample directly with the shell identity (no need to wait for adb)${RST_PRI}\n" "$PRIV_CMD"
        _env_note="adb unavailable, enabled local high-privilege direct sampling"
    else
        printf "${YEL_PRI}    Degraded    Neither su nor rish is available; start Shizuku and run via rish, or root and run via su.${RST_PRI}\n"
        printf "${YEL_PRI}    Note        The script re-probes every round, no restart needed once fixed; the menu consumes no pairing codes before the fix.${RST_PRI}\n"
        [ -z "$_env_note" ] && _env_note="adb and su/rish both unavailable; the menu will wait until you fix it"
    fi
fi
case "$_env_note" in
    'adb ready'*)
        if [ "$_env_start_bad" -eq 1 ]; then
            _warm A5 'Startup verdict' Degraded "$_env_note (but A3 start-server failed)"
            _warm_why Limited 'Connection' 'server not ready; the script still retries every round and does not exit'
        else
            _warm A5 'Startup verdict' OK "$_env_note"
        fi ;;
    'adb unavailable, enabled'*)  _warm A5 'Startup verdict' Degraded "$_env_note"
                            _warm_why Limited 'Connection path' 'Local su/rish direct sampling; CPU/MEM/NAME definitions identical to the wireless path' ;;
    *)                      _warm A5 'Startup verdict' Failed "$_env_note"
                            _warm_why Fatal 'Entering monitoring' 'Stay in the menu waiting for a fix; no pairing code consumed, no failure counted, every round re-probes' ;;
esac
printf "${CYA_PRI}----------------${RST_PRI}\n"
cleanup
_nice20_group
if [ "${_n20_bad:-0}" -eq 0 ]; then
    _warm A6 'Local priority' OK "${_n20_tot:-0} normal processes in this group at NI=-20 (${_n20_rt:-0} real-time skipped)"
else
    _warm A6 'Local priority' Degraded "${_n20_bad}/${_n20_tot} normal processes not at -20"
    _warm_why Limited 'Scheduling priority' 'renice may be restricted; each round rechecks and pulls back immediately, collection/layout/period unchanged'
fi
_WARM_BOOT="${_WARM_ANOM:-}"
_WARM_BOOT_N=${_WARM_N:-0}
_BOOT_PURGED=0                 # Clear the device table once before the first round's B group of each script run

# [Permanent failure classification] rc=71 is a deterministic environment failure such as "no time source / no fine-grained wait / unwritable mailbox dir", reproduced every round,
#   so sleep 1 reconnects would only spam warm-up endlessly.
#   2 consecutive occurrences print repair guidance and end the script (return 1 so the caller exits 0).
_main_r71() {
    if [ "$1" -eq "$CLK_NOSRC_RC" ]; then
        _F71=$(( ${_F71:-0} + 1 ))
        # [Unit idempotency] Once the stop condition is reached the count saturates at 2, so repeated runs do not change state.
        [ "$_F71" -gt 2 ] && _F71=2
        if [ "$_F71" -ge 2 ]; then
            printf 'PROCMON environment permanently unmet: 2 consecutive rc=%s, stopping auto-reconnect.\n' "$1" >&2
            printf '  Layer ② is already adb shell(uid=2000); CMD/ACK are plain-file mailboxes under TMPD, no mknod needed.\n' >&2
            printf '  Check whether D2 snapshot dir can write regular files, whether D1 sleep / D9 date are available, then look at D11 errno.\n' >&2
            cleanup
            return 1
        fi
    else
        _F71=0
    fi
    return 0
}

# [main loop] Each round first resets Layer ① anomaly accumulation to the startup-group snapshot (no cross-round accumulation),
#   then rechecks priority and adb recovery; per the A5 verdict take
#   local direct sampling or wireless connection -> run a session -> print F1 per MON_RC -> sleep 1 and reconnect.
#   MON_RC=0 means a user interruption; non-zero means monitoring interrupted (including 70 / 71 / 137 etc.).
while :; do
    _WARM_ANOM="${_WARM_BOOT:-}"
    _WARM_N=${_WARM_BOOT_N:-0}
    _n20_tick
    if [ -z "$ADB" ]; then
        if resolve_adb; then
            printf "${GRN_PRI}Detected adb recovered: %s, auto-reconnecting...${RST_PRI}\n" "$ADB"
            if [ "$ADB_FIXED" -eq 1 ]; then
                printf "${GRN_PRI}(dependency library path patched automatically: %s)${RST_PRI}\n" "$MT_LIBS"
            fi
        fi
        [ -n "$PRIV_CMD" ] || resolve_priv
    fi

    if [ -z "$ADB" ] && [ -n "$PRIV_CMD" ]; then
        _warm_grp 'B Connection'
        _warm B1 'Auto-connect' Skipped 'adb unavailable, taking local direct sampling per the A5 verdict'
        _warm_why Limited 'Connection path' 'No wireless debugging; collection/NAME/precision definitions unchanged'
        run_local_monitor
        if [ "${MON_RC:-0}" -eq 0 ]; then
            _warm F1 'Session result' OK 'Session ended (user interrupted), exiting now, no auto-reconnect'
            cleanup
            exit 0
        fi
        _warm F1 'Session result' Failed "Monitoring interrupted (rc=$MON_RC)"
        _warm_why Fatal 'This session' 'This monitoring round ended; 2 consecutive rc=71 stop auto-reconnect, other errors still reconnect after 1s'
        _main_r71 "$MON_RC" || exit 0
        sleep 1
        continue
    fi

    _warm_grp 'B Connection'
    # [Before each run] Clear leftover "unknown device" entries before the first round enters connection, then auto-
    #   reconnect / brute-force. Later main-loop reconnects do not clear, so the target already connected is not dropped.
    if [ "${_BOOT_PURGED:-0}" -eq 0 ] && [ -n "$ADB" ]; then
        adb_purge_stale 0
        _BOOT_PURGED=1
    fi
    if try_reconnect 1; then
        _warm B1 'Auto-connect' OK "Connected to ${SERIAL:-unknown serial}"
        FAIL=0
    else
        _warm B1 'Auto-connect' Failed 'Auto-discovery found no usable port'
        _warm_why Fatal 'Auto-connect' 'Switch to the menu for manual pairing or brute-force recovery; the script does not exit'
        menu_loop; _main_ml=$?
        [ "$_main_ml" -eq 0 ] || continue
        FAIL=0
    fi
    run_monitor
    if [ "${MON_RC:-0}" -eq 0 ]; then
        _warm F1 'Session result' OK 'Session ended (user interrupted), exiting now, no auto-reconnect'
        cleanup
        exit 0
    fi
    _warm F1 'Session result' Failed "Monitoring interrupted (rc=$MON_RC)"
    _warm_why Fatal 'This session' 'This monitoring round ended; 2 consecutive rc=71 stop auto-reconnect, other errors still reconnect after 1s'
    _main_r71 "$MON_RC" || exit 0
    sleep 1
done
