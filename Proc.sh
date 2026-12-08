#!/system/bin/sh
# ==========================================================================
# Proc.sh — Android 进程监视器 · ENGINE_VER=82
#
# 运行：MT 终端执行 `sh Proc.sh`。一个文件里装三层，靠 heredoc 边界分隔：
#   层① 本机控制进程：adb / su 定位、无线调试连接、端口发现与配对、
#       引擎构建与下发、会话主循环、A~C 与 F 段状态卡。
#   层② 远端 sh（adb shell 或 su -c）：环境探测、D/E 段状态卡、时钟
#       握手进程 W、每帧采集与排版、清屏与异常摘要重放。
#   层③ awk 程序：读 /proc 与 /proc/PID/{stat,status,cmdline}，
#       算 CPU / MEM / SCORE，解析 USER / NAME，输出表头与 Top 行。
#   层②/③ 写在 build_remote 的 <<'REMOTE_EOF' 内；层③ 又嵌在层② 的
#   <<'AWK_EOF' 内。两个锚点行与 `# PROCMON_ENGINE_END` 哨兵是构建和
#   校验的依据，改名、移动或删掉会破坏常驻引擎复用。
#
# 【帧周期的唯一实现】每 0.5s 一帧，只由独立时钟进程 M 的绝对网格
#   T0+n×500000us 指挥输出时刻。层② W 不自己 sleep、不算下一帧时刻、
#   不追欠账、不自行重锚（仅 M 在 REALTIME 跳变超 CLK_JUMP_US 时于帧末
#   以当前时刻重锚网格、跳过该帧 r̂ 学习）；旧的自补偿式周期机制已整块
#   删除，连前置条件不满足时的降级托底都不保留 —— 起不来就 rc=71 终止
#   会话、零出表。M↔W 不靠阻塞 read，而是「粗睡 + 序列号邮箱 + 兜底轮询」：
#   GO 的接收延迟被采集提前量吸收、不进相位；PAINTGO 由 W 按 Tn−r̂+3ms
#   定时唤醒后首次 read 直取（纯忙等实测会饿死 M，已关闭），1ms sleep 轮询
#   只兜底 M 偶发写晚的帧；常数偏置由 r̂ 一阶预测闭环补偿。
#
# 【时源按消费者分开】D9 时钟时源（M 的 date +%s%6N（16 位、1us）→
#   +%s%3N（13 位、1ms）→ /proc/uptime 循环微秒轴；按读数长度判合法性）
#   管帧时刻；D10 采样时源（/proc/uptime 两帧第一字段之差，读不到或
#   dt<0.01 / dt>60 时用 dt_fb=0.5s 常量兜底）管 CPU 环比 Δt。二者可能
#   读同一文件，但一个取绝对值坐网格、一个取差值做除数，精度后果与失败
#   后果互不影响。dt_fb 是数值除数兜底，不是帧周期机制。
#
# 【状态卡契约】进入正常监测前按执行顺序输出 A~F 六段共 32 个编号：
#   A 本机启动 / B 连接 / C 引擎下发 / D 远端启动 / E 首次出帧 / F 会话终态。
#   非 OK 行的**下一非空行**必须是 `└ 【致命度｜对影响对象：后果】`（紧邻，
#   不隔 case / fi）；致命度三级（致命 = 当前路径终止，受限 = 能继续但有
#   能力/精度/完整性损失，无碍 = 功能等价仅位置或方式差异）；影响对象固定
#   32 个，逐字对应全部 _warm_why 调用。同一编号在一轮会话里可出现多次
#   （如 D11 先 OK 后失败），每次都按各自状态决定是否带 why。
#
# 【清屏与摘要】首帧清屏擦掉 A~D 段。层② 在轮首取远端非 OK 快照；层①
#   在每次会话下发前把 A~C 非 OK 全文写进 $ENGINE_DIR/procmon_l1_anom.txt
#   （无线与本机直采两条路径都写），层② 首次清屏时与远端快照分两段重放。
#   引擎目录不可写时层① 静默跳过，层② 仍只重放远端段；层② 的 TMPD 若
#   回退到别的目录，_l1f 仍指向首选目录，读不到就跳过，不影响出帧。
#   首帧 awk 无输出不清屏，第 2 帧补上，诊断不丢。E 组在清屏后打印；
#   运行时失败行即时上屏、不进启动阶段摘要。
#
# 【注入方式】21 个常量由 build_remote 拼成 PARAM_BLOCK 写在层② 开头；
#   9 组镜像函数来自唯一的 MIRROR_SRC，层① eval、层② 构建期插入。
#   无占位符、无 sed 表达式、无字符串替换双路径。
#
# 【权限与指挥进程】层① 是 MT 终端里的 app 域交互端（连接、菜单、下发、
#   预热展示）；层② 由 `adb -s SERIAL shell sh procmon_remote.sh` 启动，
#   本身就是 uid=2000 的 shell 域进程。外源时钟 M、awk、tr、ps 等所有
#   子进程都由层② fork 并继承该权限 —— 不需要连上后重启自己，也不需要
#   再起一个「指挥进程」；层① 不应变成 shell 域，否则丢失终端交互。
#   M↔W 用两条**普通文件邮箱** CMD / ACK 通信，不调用 mknod、不建 FIFO：
#   /sdcard 是 FUSE 不实现 mknod，部分 ROM 的 SELinux 连 shell 域的
#   fifo_file:create 也拒；邮箱只要求目录能写普通文件（D2 已真探针验证），
#   与双缓冲、env、uidmap、STAT/WARN/DIED 同挂 TMPD，无需额外权限。
#
# 【设备清理】每次运行前（B0）把 adb server 里的残留「未知 device」清干净，
#   每次进入碰撞前、以及碰撞每轮开头再清一次，然后才做端口试探。清的对象：
#   所有 ${IP}:port 无线条目（含 offline / unauthorized / no permissions /
#   connecting / host / unknown 状态）+ 任意状态非 device 的条目；保留状态
#   device 且 serial 不是 IP:port 的有效设备（emulator-5554 / USB serial），
#   不误伤正常直连目标。动作 = 逐条 adb disconnect → 无参 adb disconnect
#   （全断兜底）→ kill-server + start-server（清半开 transport）→ 复读
#   devices 校验；仍有残留标 B0 降级并写明「不把它们当可用端口」。
#   系统设置「无线调试 → 已配对设备」里显示的「未知设备」是 adbd 侧配对
#   凭据记录，adb 没有删除接口、不进 adb devices、不参与端口碰撞，故不在
#   本脚本清理范围；屏幕与文档如实标出，不谎称已清。
#
# 【幂等性】同一单元重复执行，副作用必须等于执行一次：
#   纯计算函数（`_trim` / `is_port` / `_strrep` / `_ck_diff`…）输出只取决于
#   入参；构建替换（`_insert_block` 标记消费 / `_build_param_block` /
#   `_engine_intact` 每次重置 `_EI_OK`）重复调用结果逐字相同；文件写入
#   一律覆盖写（引擎 / `procmon_env` / `uidmap` / `l1_anom` / `CLK_STAT`
#   与 CMD/ACK 邮箱都用 .tmp+mv 原子替换；邮箱靠单调递增 seq 去重，
#   不追加、不删除，重复读到旧内容直接跳过），清理（`cleanup` /
#   `_clk_cleanup`）可重入。
#   三个易破口在函数内再收口一次，不依赖调用点 guard：
#   `_bp_stage_reader` 只留一个 reader（否则孤儿进程抢 fd3）、`_clk_abort`
#   只诊断一次（否则 D11+why 累积两份）、`adb_purge_stale` 的 quiet=0
#   B0 卡只打一次但清理动作照做、`_clear` 信号重入直接返回。
#   累积型是设计而非缺陷：`_WARM_ANOM` / `_WARM_N` / `_F71` / `_round` /
#   `FAIL` / BRUTE 轮次按语义递增，靠主循环每轮重置 `_WARM_BOOT` 防跨轮
#   累积，靠 `_WARM_SHOWN` / `_E_SHOWN` / `_n20_sig` / WARN 内容比对防
#   每帧重放。时间采样函数（`_ck_now` / `_now_ms`）随时钟前进，明确排除。
#
# 【握手校验·邮箱 + seq】CMD 邮箱只由 M 写（GO seq=2n-1 / PAINTGO
#   seq=2n），ACK 邮箱只由 W 写（ACK seq=3n-2 / READY seq=3n-1 /
#   DONE seq=3n）。每条消息 `seq TOKEN payload...`，写用 .tmp+mv 原子替换，
#   文件不删；读方记住已处理 seq，只有 seq 更大才消费 —— 这是防粘包、
#   防串帧、防「文件里仍是上一条消息」重复放行的唯一手段。
#   五段消息都校验令牌，校验点按收发方向分布（不是每段查三项）：
#   M 发 GO / PAINTGO，W 收 GO = 令牌 + emit/Tn/r̂ 数字、收 PAINTGO = 仅令牌；
#   W 回 ACK / READY / DONE，M 收 ACK = 令牌 + Tn 帧号 + recv/Tn 数字、
#   收 READY = 令牌 + ready 数字、收 DONE = 令牌 + recv 帧号一致 + paint/recv
#   数字。
#   任一不符或轮询超时（对端猝死）立刻带具体段名终止（M 写 .died，
#   W 走 _clk_abort → rc=70），不再把乱序、串帧或旧消息当成放行信号。
#
# 【失败语义】握手中断或邮箱轮询超时 → W 侧 _clk_abort 诊断（含 M 死因
#   或「未留死因」的原因分类） + exit 70；时钟前置条件（时源 / 细粒度等待
#   / 邮箱目录不能写普通文件）不满足 → D11 失败（带探针路径与 errno）
#   + exit 71。两者都由 main 回边按 MON_RC 打 F1「监控已中断」，且显式
#   排除在 C4「下发通道失败重喂 stdin」的 1..127 分支之外。rc=71 是确定性
#   环境失败，连续 2 次即停止自动重连并给出修复指引，不再无限刷预热；
#   用户主动信号 HUP/INT/QUIT/TERM 或 MON_RC=0 → 会话结束并退出，不继续
#   回边。其它瞬时异常仍 sleep 1 重连。
#
# 【真机语义·源码编译实证】mksh R59（2025/12/23）$(( )) 32 位有符号，
#   $((0x7fffffff+1)) = -2147483648；one-true-awk 的 sprintf("%c",0) 返回
#   空串（POSIX 未定义），故 NUL 检测靠 length(NUL)==1 校验 + 逐字符扫描兜底，
#   \001 / \033 走 POSIX \ddd 字面量；toybox 0.8.15 的 tr 不展开
#   \ooo-\ooo 转义区间（真二进制实测），SET1 逐字节列写 32 项、SET2 等长。
#   计时用字符串裁剪的小范围循环微秒轴，避开 32 位大数溢出。
#
# 【显示口径】USER 每帧读 /proc/PID/status 的 Uid: 现算；非应用 uid→名字
#   表落 procmon_uidmap 跨帧/跨会话复用（只在缺项时重查 ps/ls/passwd）。
#   NAME 取 cmdline 完整参数（控制字符由 toybox tr 归一为可打印字符后再
#   还原，非逐字节原样）；主路径不截断，NAME_MAX=3072 仅降级托底，末列零宽。
#   CPU = Δ(utime+stime) / 系统总 ticks 差 dtk ×100；dtk 不可用时回退
#   Δ/(CLK_TCK×dt)×100/NCPU；无 100 夹顶、2 位小数。MEM = stat 字段24
#   RSS × PAGESZ/1024 / MemTotal ×100，2 位小数；SCORE=(CPU+MEM)/2。
#   红 = CPU≥90 或 MEM≥70 整行全字段红，黄 = 未红且某列环比 >70% 只该列黄。
#   完整命令行 > 刷新周期 > 一切优化。
#
# 【维护契约】改层②/层③ 行为必须递增 ENGINE_VER（否则常驻引擎按版本戳
#   继续复用旧副本）；层②/层③ heredoc 内的**注释文字**同样会写进落盘引擎，
#   故注释订正也须递增版本戳，否则设备上仍是含旧文案的旧副本。
#   改层② 的 _warm* 镜像必须两份同步；新增占位符必须同时补
#   _build_param_block 的赋值行与层② 的变量引用；增删 _warm_why 的
#   影响对象必须同步头部 32 个声明；设备清理只在层① 连接层，新增/改动调用点
#   必须同时覆盖「启动 B0 / 碰撞入口 / 碰撞每轮」三处；自监视脚本的
#   [READ] 文案随口径同步。新增任何会打印状态卡或写共享状态的函数，
#   必须自带重复调用 guard 或累积重置点（见【幂等性】）。
#   当前规格见《当前规格说明.md》：第 2 节状态卡契约、第 5 节时钟、
#   第 8 节真机兼容、第 10 节维护契约、第 11 节验证、第 15 节源码编译
#   实证、附录 A~E 清单。
# ==========================================================================

IP="127.0.0.1"                # adb↔adbd 同机走回环；只剩端口要发现
ANCHOR=""
HINT_PORT=34351
LAST_OK_PORT=""               # 本次运行里连成功过的端口，纯内存不落文件

case "$0" in
    */*) SELF_DIR=${0%/*} ;;
    *)   SELF_DIR=$PWD ;;
esac

# 【常量】阈值、目标周期、时钟参数、碰撞范围与颜色。ENGINE_VER 同时是
#   常驻引擎（procmon_remote.sh / procmon_engine.awk）的版本戳；源码里
#   REMOTE_EOF / AWK_EOF 内的任何内容（含注释）有改动就递增，否则落盘
#   文件会被 _engine_intact 按版本戳继续复用。
#
# 【影响对象】固定 32 个，逐字对应全部 _warm_why 调用，不可自造：
#   连接 / 自动连接 / 进入监测 / 连接路径 / 碰撞速度 / 碰撞期手工输入 /
#   洗牌随机性 / 引擎构建 / 引擎位置 / 引擎来源 / 下发通道 / 路径表示 /
#   启动耗时 / 快照位置 / 采集速度 / 采集数据 / 调度优先级 / NAME 完整性 /
#   ADB 定位 / 本帧 / 本轮碰撞 / 本轮监测 / 本次输入 / 本次选择 /
#   本次会话 / 本次配对 / 本次连接 / 碰撞路径 / 时钟时源 / 采样时源 /
#   外源模块 / 帧相位。
#   增删 _warm_why 时先改这里，再同步《当前规格说明.md》的清单。
ENGINE_VER=82

# 【镜像单一来源】9 组函数在层①/层② 都从这里取，构建期一次拼接注入层②，
#   结构上不可能两份不一致。层① 用 eval 定义；层② 由 build_remote 插入。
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
    _n20_quiet=${1:-0}          # 1 = 启动期静默复核，不重复打印
    if [ "$_n20_tot" -gt 0 ] && [ "$_n20_bad" -eq 0 ]; then
        if [ "$_n20_quiet" -eq 1 ]; then
            :
        elif [ "$_n20_dead" -gt 0 ]; then
            printf 'PROCMON 优先级：进程组 %s，普通进程 %s 个 NI 全为 -20（跳过实时 %s 个；扫描期 %s 个短命进程已退出，不计入）\n' \
                "$_n20_my" "$_n20_tot" "$_n20_rt" "$_n20_dead"
        else
            printf 'PROCMON 优先级：进程组 %s，普通进程 %s 个 NI 全为 -20（跳过实时 %s 个）\n' \
                "$_n20_my" "$_n20_tot" "$_n20_rt"
        fi
    else
        if [ "$_n20_quiet" -eq 0 ]; then
            printf 'PROCMON 优先级：进程组 %s，%s/%s 个普通进程 NI≠-20（renice 可能受限；实时 %s 个已跳过；扫描期 %s 个短命进程已退出）\n' \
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
        printf 'PROCMON 优先级：进程组 %s，已把 %s 个降级进程立刻拉回 -20（跳过实时 %s 个）\n' \
            "$_n20_my" "$_n20_fixed" "$_n20_rt"
    elif [ "$_n20_bad" -gt 0 ]; then
        printf 'PROCMON 优先级：进程组 %s，仍有 %s 个进程未到 -20（本轮拉回 %s；renice 可能受限；扫描期 %s 个短命进程已退出）\n' \
            "$_n20_my" "$_n20_bad" "$_n20_fixed" "$_n20_dead" >&2
    fi
    return 0
}
_warm()     {
    _w_line="  [$1] $2：$3  $4"
    case "$3" in
        OK) : ;;
        *)  # 【单元幂等】连续重复同一张非 OK 卡（已是摘要末行）不再上屏、
            #   不再往 _WARM_ANOM 追加、不再递增 _WARM_N。主循环每轮会
            #   重置 _WARM_ANOM，末行判据随之失效，不误伤每轮状态卡。
            case "${_WARM_ANOM:-}" in
                *"$_w_line
") return 0 ;;
            esac ;;
    esac
    printf '  [%s] %s：%s  %s\n' "$1" "$2" "$3" "$4"
    case "$3" in
        OK) : ;;
        *)  _WARM_ANOM="${_WARM_ANOM:-}$_w_line
"
            _WARM_N=$(( ${_WARM_N:-0} + 1 )) ;;
    esac
}
_warm_why() {
    _ww_line="        └ 【$1｜对$2：$3】"
    # 【单元幂等】同一条 why 已是摘要末行时不再上屏、不再追加。
    # 新的非 OK 状态卡会把末行换成状态卡行，其后 why 仍正常打印。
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

INTERVAL=0.5                  # 目标帧间隔；唯一实现 = M 的 T0+n×500000us 绝对网格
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
PAIRED=0                   # 配对成功过一次即长期有效

# 会话级清理：回收后台作业与临时状态，不动常驻引擎文件。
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

# 纯参数展开去首尾空白，零外部命令。
_trim() {
    case $- in *f*) _tm_f=1 ;; *) _tm_f=0; set -f ;; esac
    set -- $1
    _tm_v="$*"
    _tm_v=${_tm_v%"$_CR"}
    printf '%s' "$_tm_v"
    [ "$_tm_f" -eq 0 ] && set +f
    return 0
}

# 探测 timeout / awk / sed，决定后续走哪条实现路径。
_tool_ok() {
    case "$1" in
        timeout) [ -n "$TIMEOUT_BIN" ] && "$TIMEOUT_BIN" 1 true >/dev/null 2>&1 ;;
        awk)     awk 'BEGIN{exit 0}' >/dev/null 2>&1 ;;
        sed)     printf 'x\n' | sed 's/x/y/' >/dev/null 2>&1 ;;
        *)       return 1 ;;
    esac
}

# 菜单输入解析：先置空再判 [ -n ]，末行无换行的有效输入不能误判 EOF。
parse_menu() {
    MENU_PICK=""
    _p=$(_trim "$1")
    case "$_p" in
        1|2) MENU_PICK="$_p"; return 0 ;;
        *)   return 1 ;;
    esac
}

# 端口合法性校验（1..65535，纯数字）。
is_port() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 5 ] || return 1
    case "$1" in 0*) return 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# 无线调试配对码格式校验。
is_pair_code() {
        case "$1" in
        [0-9][0-9][0-9][0-9][0-9][0-9]) return 0 ;;
        *) return 1 ;;
    esac
}


ADB=""                     # 最终可用的 adb 命令，优先存绝对路径
ADB_BIN="${ADB_BIN:-}"     # 允许运行前 export ADB_BIN=/绝对路径 指定
ADB_LAST=""
ADB_PROBE_LOG=""
ADB_DIAG=""                # noexec / missing_lib / missing，决定自检指引
PRIV_CMD=""                # su -c / rish -c 的本机直采前缀
MT_LIBS=""                 # 实际生效的 MT 依赖库目录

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

# 带超时执行；设备无 timeout 时退化为直接执行，不卡死整段。
_tmo() {
    _tmo_n="$1"; shift
    [ -n "$ADB" ] || return 1
    shift                      # 丢掉字面量 adb
    set -- "$ADB" "$@"
    if [ "$HAS_TIMEOUT" -eq 1 ]; then
        "$TIMEOUT_BIN" "$_tmo_n" "$@"
    else
        "$@"
    fi
}


# 验证候选 adb 可执行且 --version 正常；区分缺库 / 无执行位 / 缺失。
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

# 扫 MT 常见目录找 adb，缺动态库时补 LD_LIBRARY_PATH。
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

# 把 ADB 定为绝对路径；ADB_BIN 环境变量优先，探测日志供 A2/A4 使用。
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
        ADB_PROBE_LOG="${ADB_PROBE_LOG}    [自动重试] LD_LIBRARY_PATH += ${MT_LIBS}\n"
        ADB_DIAG=""
        if _ra_scan; then ADB_FIXED=1; return 0; fi
    fi
    return 1
}

# 验证 su / rish 能取得 shell(2000) 身份并可读 /proc/1/stat。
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

# 无线 adb 不可用时，解析本机高权限直采的命令前缀。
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
# 连接后校验设备身份与 shell 可用性，避免连到错的设备。
verify_target() {
    _vt_s="$1"
    [ -n "$_vt_s" ] || return 1
    _vt_probe=$(_tmo 6 adb -s "$_vt_s" shell 'printf PROCMON_OK' 2>/dev/null)
    case "$_vt_probe" in
        *PROCMON_OK*) ;;
        *)
            ADB_LAST="adb -s $_vt_s shell 无响应（设备 offline / unauthorized？）"
            return 1 ;;
    esac
    if [ -n "$LOCAL_SNO" ]; then
        _vt_rs=$(_tmo 6 adb -s "$_vt_s" shell 'getprop ro.serialno' 2>/dev/null)
        [ -n "$_vt_rs" ] && _vt_rs=${_vt_rs%%[ 	]*}
        if [ -n "$_vt_rs" ] && [ "$_vt_rs" != "$LOCAL_SNO" ]; then
            printf "${YEL_PRI}PROCMON 提示：序列号与本机登记值不同（远端=%s 本机=%s），不影响连接。${RST_PRI}\n" \
                "$_vt_rs" "$LOCAL_SNO" >&2
        fi
    fi
    SERIAL="$_vt_s"
    return 0
}

# 解析 connect 回显：成功 / 已连接 / 失败 三种语义分开。
connect_says_ok() {
    case "$1" in
        *'connected to'*|*'Connected to'*|*'already connected'*|*'Already connected'*) return 0 ;;
        *) return 1 ;;
    esac
}

# 识别 stale 连接（devices 表里有、实际不可用）。
adb_stale() {
    _tmo 4 adb devices 2>/dev/null | awk -v ip="$IP" '
        $1 ~ ("^" ip ":[0-9]+$") && NF >= 2 && $2 != "device" { bad = 1 }
        END { exit !bad }'
}
# kill-server + start-server 自愈，配合 settle_connect 等待稳定。
adb_heal() {
    [ -n "$ADB" ] || return 1
    _tmo 4 adb kill-server >/dev/null 2>&1 || return 1
    _tmo 6 adb start-server >/dev/null 2>&1 || return 1
    return 0
}

# 【设备清理】把 adb server 里残留的「未知 device」清干净再碰撞。
#   quiet=0 打 B0 状态卡（启动段，含 OK/降级/失败 + why）；quiet=1 只在
#   确实清掉条目或仍有残留时打一行进度（碰撞入口与每轮），正常干净时不刷屏。
#   返回 1 仅当 adb 不可用或 server 重置失败；其余尽力而为、返回 0。
adb_purge_stale() {
    _pg_quiet=${1:-0}
    # 【幂等】同进程内 quiet=0 的 B0 状态卡只打一次；重复调用仍完整执行
    #   清理动作（adb 可能刚恢复），只把反馈降为 quiet 进度，不重复上屏、
    #   不往 _WARM_ANOM 累积第二份。quiet=1 的每轮进度不受影响。
    _pg_emit=$_pg_quiet
    if [ "$_pg_quiet" -eq 0 ]; then
        if [ "${_PG_B0_SHOWN:-0}" -eq 1 ]; then _pg_emit=1
        else _PG_B0_SHOWN=1; fi
    fi
    _pg_n=0
    _pg_left=0
    if [ -z "$ADB" ]; then
        if [ "$_pg_emit" -eq 0 ]; then
            _warm B0 设备清理 失败 'adb 不可用，无法读取设备表'
            _warm_why 受限 碰撞路径 '无 adb 时走本机直采或菜单，碰撞不会启动，也不存在残留 transport 干扰'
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
            # 状态 device 且非 IP:port 的有效设备保留；其余全部列入清理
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
    # 无参 disconnect 是全断兜底；部分精简 adb 不支持，忽略 rc 即可
    _tmo 4 adb disconnect >/dev/null 2>&1
    if ! adb_heal; then
        if [ "$_pg_emit" -eq 0 ]; then
            _warm B0 设备清理 失败 "adb server 重置失败（已断开 $_pg_n 条）"
            _warm_why 受限 碰撞路径 'server 未就绪；碰撞每轮仍重试清理，端口表全量试探不依赖 devices 残留条目'
        else
            printf 'PROCMON 碰撞前设备清理：adb server 重置失败（已断开 %s 条）\n' "$_pg_n" >&2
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
            _warm B0 设备清理 OK \
                "已断开 $_pg_n 条残留条目，adb devices 干净（有效非无线设备保留；UI 配对记录不在此列）"
        else
            [ "$_pg_n" -gt 0 ] && \
                printf 'PROCMON 碰撞前设备清理：已断开 %s 条残留条目，设备表干净\n' "$_pg_n"
        fi
    else
        if [ "$_pg_emit" -eq 0 ]; then
            _warm B0 设备清理 降级 "断开 $_pg_n 条后仍剩 $_pg_left 条残留"
            _warm_why 受限 碰撞路径 '残留条目不进入 ports_from_devices 的可用端口集合；碰撞按回环端口表全量试探，不把它们当已连接设备'
        else
            printf 'PROCMON 碰撞前设备清理：断开 %s 条后仍剩 %s 条残留（不参与端口表）\n' \
                "$_pg_n" "$_pg_left"
        fi
    fi
    return 0
}
# 连接后短暂等待，避免刚连上就下发引擎。
settle_connect() {
    _sc_p="$1"; _sc_raw="$2"; _sc_quiet=${3:-0}
    ADB_LAST="$_sc_raw"
    if ! connect_says_ok "$_sc_raw"; then
        [ "$_sc_quiet" -eq 1 ] || \
            printf 'PROCMON 端口 %s：adb connect 原文「%s」\n' "$_sc_p" "$_sc_raw"
        return 1
    fi
    _sc_try=0
    _sc_reason=""
    while [ "$_sc_try" -lt 3 ]; do
        _sc_try=$((_sc_try + 1))
        if verify_target "${IP}:${_sc_p}"; then
            printf "${GRN_PRI}PROCMON 端口 %s 已连上｜实际序列号 %s${RST_PRI}\n" \
                "$_sc_p" "${IP}:${_sc_p}"
            return 0
        fi
        _sc_reason="$ADB_LAST"
        _sc_devs=$(ports_from_devices)
        while IFS= read -r _sc_s; do
            [ -n "$_sc_s" ] || continue
            [ "$_sc_s" = "${IP}:${_sc_p}" ] && continue
            if verify_target "$_sc_s"; then
                printf "${GRN_PRI}PROCMON 端口 %s 已连上｜实际序列号 %s${RST_PRI}\n" \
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
                printf "${YEL_PRI}PROCMON 端口 %s：adb server 重置失败（kill/start-server 异常）${RST_PRI}\n" \
                    "$_sc_p"
                return 1
            fi
            _sc_raw=$(_tmo 8 adb connect "${IP}:${_sc_p}" 2>&1)
            ADB_LAST="$_sc_raw"
            if ! connect_says_ok "$_sc_raw"; then
                if [ "$_sc_quiet" -eq 1 ]; then
                    printf 'PROCMON 端口 %s：重置后重连失败（%s）\n' \
                        "$_sc_p" "$_sc_raw"
                else
                    printf "${YEL_PRI}PROCMON 端口 %s 重置后重连失败：%s${RST_PRI}\n" \
                        "$_sc_p" "$_sc_raw"
                fi
                return 1
            fi
        fi
    done
    if [ "$_sc_quiet" -eq 1 ]; then
        printf 'PROCMON 端口 %s：connect 成功但设备不可用（%s）\n' "$_sc_p" "$_sc_reason"
        return 1
    fi
    printf "${YEL_PRI}PROCMON 端口 %s 连接诊断：connect 成功，但设备校验未通过${RST_PRI}\n" "$_sc_p"
    printf '    adb connect 原文 : %s\n' "$_sc_raw"
    printf '    已尝试序列号     : %s 及设备表内全部 device 条目\n' "${IP}:${_sc_p}"
    printf '    最后失败原因     : %s\n' "$_sc_reason"
    printf '    adb devices      :\n'
    _tmo 6 adb devices 2>&1 | while IFS= read -r _sc_l; do printf '      %s\n' "$_sc_l"; done
    printf '    提示：unauthorized → 请在设备上点「允许无线调试」；offline → 重开无线调试开关\n'
    return 1
}

# 端口来源①：adb devices 里的 host:port。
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

# 端口来源②：adb mdns services。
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

# 端口来源③：系统属性里的无线调试端口。
ports_from_props() {
    getprop 2>/dev/null | awk -F'[][]' '
        /port/ && /adb|tls/ {
            key=$2; val=$4
            if (val ~ /^[0-9]+$/ && val > 1024 && val < 65536 &&
                key !~ /pair/ && !seen[val]++) print val
        }'
}

# 端口来源④：/proc/net/tcp 的监听端口。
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

# 单端口 connect + 校验；成功记 LAST_OK_PORT，供下次优先复用。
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
        LAST_OK_PORT="$_tp_p"      # 下次自动重连优先试它
        return 0
    fi
    show_adb_state
    return 1
}

# 把当前连接诊断打到启动屏。
show_adb_state() {
    printf "${YEL_PRI}--- adb devices ---${RST_PRI}\n"
    _tmo 6 adb devices 2>&1 | while IFS= read -r _sa_l; do
        printf '    %s\n' "$_sa_l"
    done
    printf "${YEL_PRI}--- 最近一次 adb 输出 ---${RST_PRI}\n"
    printf '    %s\n' "$ADB_LAST"
}

# 自动重连：先复用上次成功端口，再按候选表逐个试探。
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
            printf "${GRN_PRI}PROCMON 已直接连上 %s${RST_PRI}\n" "$_tr_direct"
        return 0
    fi

    [ "$_tr_verbose" -eq 1 ] && \
        printf 'PROCMON 未直接连上，先试 %s:%s …\n' "$IP" "$HINT_PORT"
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
            printf "${GRN_PRI}PROCMON %s:%s 直连成功${RST_PRI}\n" "$IP" "$_tr_hint_ok"
        return 0
    fi
    [ "$_tr_verbose" -eq 1 ] && \
        printf "${YEL_PRI}PROCMON %s:%s 未通，继续其它自动发现…${RST_PRI}\n" \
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

# 人工配对；成功一次后 PAIRED 长期有效，菜单不再消耗配对码。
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
            [ -n "$_dp_out" ] || _dp_out="adb 未执行（二进制不可用或调用被跳过）"
            printf "${RED_PRI}配对失败：%s${RST_PRI}\n" "$_dp_out"
            ADB_LAST="$_dp_out"
            return 1 ;;
    esac
    printf "${GRN_PRI}配对成功，等待 adb 自动连回…${RST_PRI}\n"
    PAIRED=1
    sleep 1
    if try_reconnect; then return 0; fi
    ADB_LAST="配对已完成，但本机自动发现（mDNS / 属性 / 监听端口）未找到连接端口"
    printf "${YEL_PRI}%s${RST_PRI}\n" "$ADB_LAST"
    return 2
}

# 菜单碰撞用的毫秒时钟：字符串裁剪，避开 mksh 32 位大数溢出。
_now_ms() {
    _nm=$(date +%s%N 2>/dev/null)
    case "$_nm" in
        ''|*[!0-9]*)
            _nm=$(date +%s 2>/dev/null)
            case "$_nm" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
            _nm=${_nm#??????}          # 秒低 4 位
            printf '%s000' "$_nm" ;;   # 毫秒恒 0，单位仍是 ms
        *)
            _sec=${_nm%?????????}      # 前段 = 秒
            _ns=${_nm#$_sec}           # 后 9 位 = 纳秒
            _ms=${_ns%??????}          # 前 3 位 = 毫秒
            _lo=${_sec#??????}         # 秒低 4 位
            printf '%s%s' "$_lo" "$_ms" ;;
    esac
}

# 【NI 复核】层① 与层② 各有一份逐字相同的实现：只给本进程组的普通
#   进程设 NI=-20，跳过实时调度进程；每轮复核、状态签名不变则静默。

# 枚举本进程组的普通进程，实时调度进程跳过。

# 对未达标进程 fork renice，记录成功 / 失败 / 扫描期退出数。

# 扫描当前 NI 状态，产出 bad / fixed / dead / rt / tot。

# 启动时对本进程组做一次优先级复核。

# 每轮复核：状态签名不变则静默，降级立刻拉回并提示。

# 端口碰撞·独立读取用户输入，不阻塞扫描 worker。
_bp_stage_reader() {
    # 【幂等】同一碰撞会话只允许一个 reader。重复调用直接返回，否则会
    #   fork 出第二个后台读手、覆盖 BRUTE_READER_PID 让第一个变孤儿，
    #   且两个进程共享 fd3 的同一打开文件描述、抢走彼此的输入行。
    #   命中或退出时调用方把 BRUTE_READER_PID 置空，下次才允许重建。
    if [ -n "${BRUTE_READER_PID:-}" ]; then
        if kill -0 "$BRUTE_READER_PID" 2>/dev/null; then return 0; fi
        wait "$BRUTE_READER_PID" 2>/dev/null
        BRUTE_READER_PID=""
    fi
    if ( exec 3<&0 ) 2>/dev/null; then
        exec 3<&0
    else
        exec 3</dev/null
        printf "${YEL_PRI}PROCMON 提示：标准输入不可读，碰撞期端口输入框已禁用（不影响自动碰撞）${RST_PRI}\n" >&2
        _warm B3 碰撞通道 降级 '标准输入不可读，端口输入框禁用'
        _warm_why 受限 碰撞期手工输入 '自动碰撞仍全覆盖；只是不能手动插队输端口'
    fi
    ( trap - 0 1 2 15
      while IFS= read -r _bp_l; do
          _bp_up=$(_trim "$_bp_l")
          if is_port "$_bp_up"; then
              printf 'PROCMON 已收到端口 %s，正在停止碰撞并连接…\n' "$_bp_up"
              printf '%s\n' "$_bp_up" >> "$_bp_inf"
              printf '1' > "$_bp_stopf"
          else
              printf 'PROCMON 忽略非端口输入「%s」，继续碰撞\n' "$_bp_up"
          fi
      done ) <&3 3<&- &
    BRUTE_READER_PID=$!
}

# 端口碰撞·纯 shell 洗牌分片（无 shuf，零端口遗漏零重复）。
_bp_stage_shuffle() {
        # 【单元幂等】seed 按轮次缓存：同一轮重复执行复用同一个 seed，
        #   不因 date +%s 跨秒而洗出不同顺序；换轮才重算，随机性不变。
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

# 端口碰撞·生成 30000~49999 候选集合。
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

# 端口碰撞·并发 connect，并发数由 BRUTE_JOBS / JOBS_AUTO 控制。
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
                            printf 'PROCMON 碰撞 第%s轮 %s 路进行中（分片1 已试 %s）\n' \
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

# 端口碰撞·汇总命中与失败计数。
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

# 端口碰撞·等待 worker 收敛并回收。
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
                printf 'PROCMON 端口 %s 未通，继续碰撞\n' "$_bp_ul"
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

# 端口碰撞·按命中率动态调整并发与批次。
_bp_stage_tune() {
        printf 'PROCMON 第%s轮 实际试 %s/%s 个端口均未命中，重新洗牌继续（设备表已清、server 已重置，Ctrl+C 退出）\n' \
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
                        printf 'PROCMON 并发探测 %s 路（基准 %s 端口/s）\n' \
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
                        printf 'PROCMON 并发 %s→%s 路（实测 %s 端口/s，增益 >5%%）\n' \
                            "$_bp_old" "$_bp_best_j" "$_bp_best_r"
                    else
                        BRUTE_JOBS=$_bp_best_j
                        _bp_probe_j=0; _bp_probe_r=0; _bp_probe_n=0
                        if [ "$_bp_conv" -eq 1 ]; then
                            _bp_hold=10
                            printf 'PROCMON 并发回 %s 路（实测无提升；保持收敛）\n' "$BRUTE_JOBS"
                        else
                            _bp_fails=$((_bp_fails + 1))
                            _bp_sdir=$(( -_bp_sdir ))
                            if [ "$_bp_fails" -ge 2 ]; then
                                _bp_hold=10; _bp_fails=0; _bp_conv=1; _bp_sdir=1
                            fi
                            printf 'PROCMON 并发回 %s 路（实测无提升；换方向再试）\n' "$BRUTE_JOBS"
                        fi
                    fi
                fi
            fi
        fi
}
# 端口碰撞主流程：分片 → 并发试探 → 用户输入可随时停止 → 命中即回。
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
    _bp_hitf="$_bp_dir/procmon_hit.tmp"     # worker 撞中的端口
    _bp_inf="$_bp_dir/procmon_in.tmp"       # 用户输入队列，跨轮保留
    _bp_stopf="$_bp_dir/procmon_stop.tmp"   # 用户输入到达的停止信号
    _bp_ufseen=0
    _bp_best_j=$BRUTE_JOBS; _bp_best_r=0
    _bp_probe_j=0; _bp_probe_r=0; _bp_probe_n=0
    _bp_sdir=1; _bp_hold=0; _bp_fails=0; _bp_conv=0
    rm -f "$_bp_hitf" "$_bp_inf" "$_bp_stopf" \
          "$_bp_dir"/procmon_b*.tmp "$_bp_dir"/procmon_c*.tmp 2>/dev/null

    printf "${YEL_PRI}PROCMON 选项 1 → %s:%s-%s 随机并发碰撞（%s 路起步，路数按实测吞吐自适应，命中即停）${RST_PRI}\n" \
        "$IP" "$BRUTE_LO" "$BRUTE_HI" "$BRUTE_JOBS"
    printf "${YEL_PRI}碰撞进行中可直接输入端口并回车，会立即优先尝试（Ctrl+C 退出）${RST_PRI}\n"
    # 【每次进入碰撞前】先清干净，再启动 reader / worker
    adb_purge_stale 1
    _warm B3 碰撞通道 OK "目录 $_bp_dir 可写 / $BRUTE_JOBS 路自适应 / 每轮清理设备表+重置 server"

    _bp_stage_reader
    _bp_round=0
    while :; do
        _bp_round=$((_bp_round + 1))
        _n20_tick
        if ! adb_purge_stale 1; then
            printf "${YEL_PRI}PROCMON 设备清理 / adb server 重置失败，跳过本轮盲撞，2s 后重试${RST_PRI}\n"
            _warm B3 碰撞通道 降级 '设备清理 / adb server 重置失败，跳过本轮盲撞'
            _warm_why 受限 本轮碰撞 '2s 后重试；不残留 host/connecting 半开 transport，也不把残留条目当可用端口'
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
                printf "${YEL_PRI}PROCMON 链路超时：无线调试可能已关闭 / IP 暂不可达；下轮自动重置${RST_PRI}\n"
                _warm B3 碰撞通道 降级 '链路探测超时（SYN 被 DROP 而非 RST）'
                _warm_why 受限 本轮碰撞 '下轮自动重置；避免 2 万端口被 20s 超时拖成小时级'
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
            printf "${GRN_PRI}PROCMON 命中 %s:%s（第%s轮）${RST_PRI}\n" \
                "$IP" "$_bp_hit" "$_bp_round"
            _warm B3 碰撞通道 OK "命中 $_bp_hit（第 $_bp_round 轮），worker/reader 已回收"
            return 0
        fi
        if [ "$_bp_sum" -lt "$_bp_total" ]; then
            if [ ! -f "$_bp_stopf" ] && [ ! -s "$_bp_hitf" ] && [ ! -s "$_bp_inf" ]; then
                printf "${YEL_PRI}PROCMON 第%s轮 试 %s/%s 提前收工：链路变慢或无线调试被重开，下轮自动重置${RST_PRI}\n" \
                    "$_bp_round" "$_bp_sum" "$_bp_total"
                sleep 2
            else
                printf 'PROCMON 第%s轮 试 %s/%s 提前收工（用户输入/命中校验已处理），继续碰撞\n' \
                    "$_bp_round" "$_bp_sum" "$_bp_total"
            fi
            continue
        fi
        _bp_stage_tune
    done
}

# 主菜单：显示环境结论与可执行操作。
show_menu() {
    printf '\n'
    printf "${CYA_PRI}1${RST_PRI}  随机并发碰撞连接端口（%s-%s）\n" "$BRUTE_LO" "$BRUTE_HI"
    printf "${CYA_PRI}2${RST_PRI}  首次配对填写配对码以及端口\n"
    printf '  碰撞中也可直接输入端口并回车，会立即优先尝试\n'
    printf '请选择 1/2 : '
}

# 失败提示，最多 MAX_FAIL_HINT 次，避免刷屏。
fail_hint() {
    FAIL=$((FAIL + 1))
    if [ "$FAIL" -ge "$MAX_FAIL_HINT" ]; then
        printf "${RED_PRI}已连续失败 %s 次：请打开「设置 → 更多设置 → 开发者选项 → 无线调试」，\n" "$FAIL"
        printf "确认已连接 Wi-Fi、开关已打开；配对码一次一码，配对端口与连接端口不是同一个。${RST_PRI}\n"
    else
        printf "${RED_PRI}连接失败（%s/%s）。${RST_PRI}\n" "$FAIL" "$MAX_FAIL_HINT"
    fi
    show_adb_state
    if [ "$PAIRED" -eq 1 ]; then
        printf "${YEL_PRI}已配对过：选 1 会在 %s-%s 并发碰撞，也可直接输入端口回车优先尝试。${RST_PRI}\n" \
            "$BRUTE_LO" "$BRUTE_HI"
        printf "${YEL_PRI}若显示 offline/unauthorized：关再开无线调试（连接端口会变），再抄新端口。${RST_PRI}\n"
    else
        printf "${YEL_PRI}若显示 unauthorized：先选 2 完成配对；若显示 offline：关再开无线调试。${RST_PRI}\n"
    fi
    printf '重新给出选项…\n'
}

# 人工恢复循环；adb 恢复后自动跳出，回到 main 主循环。
menu_loop() {
    while :; do
        _n20_tick
        if [ -z "$ADB" ]; then
            if resolve_adb; then
                printf "${GRN_PRI}检测到 adb 已恢复：%s，自动重连…${RST_PRI}\n" "$ADB"
                try_reconnect && return 0
            fi
            [ -n "$PRIV_CMD" ] || resolve_priv
            if [ -n "$PRIV_CMD" ]; then return 2; fi
        fi
        _warm B2 人工连接 OK '已给出菜单（选 1 碰撞 / 选 2 配对；Ctrl+C 退出）'
        show_menu
        _ml_ans=""
        read -r _ml_ans || { [ -n "$_ml_ans" ] || _bye; }
        parse_menu "$_ml_ans" || {
            printf "${RED_PRI}无效输入，选项只能由 1 或 2 选择（可带空格）。${RST_PRI}\n"
            _warm B2 人工连接 失败 "本次输入非法（$_ml_ans）"
            _warm_why 无碍 本次输入 '重给菜单；不消耗配对码、不计失败'
            continue
        }

        if [ -z "$ADB" ]; then
            printf "${RED_PRI}adb 尚未就绪，本次选择未执行（配对码/端口未消耗、不计失败）。${RST_PRI}\n"
            printf "${YEL_PRI}请按上方「环境自检」修好 adb；修好后脚本每轮自动重探测。${RST_PRI}\n"
            printf '重新给出选项…\n'
            _warm B2 人工连接 失败 'adb 尚未就绪，本次选择未执行'
            _warm_why 无碍 本次选择 '配对码/端口未消耗、不计失败；修好后每轮自动重探测'
            continue
        fi

        if [ "$MENU_PICK" = "1" ]; then
            if brute_ports; then
                _warm B2 人工连接 OK "碰撞命中 ${SERIAL:-$IP}"
                return 0
            fi
            _warm B2 人工连接 失败 '碰撞路径未能连上'
            _warm_why 致命 碰撞路径 '改选 2 配对或修好目录/链路；脚本不主动退出，重新给选项'
            fail_hint

        else
            printf 'WLAN 配对码:'
            _ml_code=""
        read -r _ml_code || { [ -n "$_ml_code" ] || _bye; }
            _ml_code=$(_trim "$_ml_code")
            if ! is_pair_code "$_ml_code"; then
                printf "${RED_PRI}配对码需为 6 位数字。${RST_PRI}\n"
                continue
            fi
            printf "IP 地址和端口 %s:" "$IP"
            _ml_port=""
        read -r _ml_port || { [ -n "$_ml_port" ] || _bye; }
            _ml_port=$(_trim "$_ml_port")
            if ! is_port "$_ml_port"; then
                printf "${RED_PRI}端口需为 1~65535 的纯数字。${RST_PRI}\n"
                continue
            fi
            do_pair "$_ml_port" "$_ml_code"
            _dp_rc=$?
            if [ "$_dp_rc" -eq 0 ]; then
                _warm B2 人工连接 OK '配对成功并已自动连回'
                return 0
            fi
            if [ "$_dp_rc" -eq 1 ]; then
                _warm B2 人工连接 失败 '配对未成功'
                _warm_why 致命 本次配对 '配对码一次一码；可改选 1 碰撞，脚本不主动退出'
                fail_hint; continue
            fi
            _warm B2 人工连接 降级 '配对已生效，但自动发现未找到连接端口'
            _warm_why 受限 自动连接 '需人工填「无线调试」主页面顶部端口；该端口不等于配对弹窗端口'

            printf "${YEL_PRI}配对已生效（长期有效，不用再输配对码）。${RST_PRI}\n"
            printf "${YEL_PRI}请看「无线调试」主页面顶部的 IP 地址和端口，把其中的端口填进来；${RST_PRI}\n"
            printf "${YEL_PRI}它不是刚才配对弹窗里的那个端口。${RST_PRI}\n"
            printf "${YEL_PRI}直接回车可试已知可用的 %s（上次成功端口优先）。${RST_PRI}\n" \
                "${LAST_OK_PORT:-$HINT_PORT}"
            while :; do
                printf "连接端口 %s:" "$IP"
                _ml_conn=""
        read -r _ml_conn || { [ -n "$_ml_conn" ] || _bye; }
                _ml_conn=$(_trim "$_ml_conn")
                if [ -z "$_ml_conn" ]; then
                    _ml_conn="${LAST_OK_PORT:-$HINT_PORT}"
                fi
                if ! is_port "$_ml_conn"; then
                    printf "${RED_PRI}端口需为 1~65535 的纯数字，重新输入。${RST_PRI}\n"
                    continue
                fi
                if [ "$_ml_conn" = "$_ml_port" ]; then
                    printf "${RED_PRI}这和刚才的配对端口相同。配对端口只用于配对，不能连接；${RST_PRI}\n"
                    printf "${RED_PRI}请抄「无线调试」主页面顶部那个不同的端口。${RST_PRI}\n"
                    continue
                fi
                if try_port "$_ml_conn"; then
                    _warm B2 人工连接 OK "补问端口 $_ml_conn 已连上"
                    return 0
                fi
                _warm B2 人工连接 失败 "补问端口 $_ml_conn 未通"
                _warm_why 致命 本次连接 '回到菜单重新给选项；配对已生效，不用再输配对码'
                break
            done
            fail_hint
        fi
    done
}

# 【层②/③ 构建】把 REMOTE_EOF 内的远端脚本与 AWK_EOF 内的 awk 程序组装
#   成一份 REMOTE，再把 PARAM_BLOCK（21 常量）与 MIRROR_SRC（9 组函数）
#   一次拼接进块槽。_esc_paths 先算出 _EP_SQ 供 TMPD_PREF 取值；没有
#   占位符、没有 sed 表达式、没有字符串替换双路径。sed 可用时锚点行
#   还用于预抽 awk 副本，缺失则由层② 从内嵌 AWK_EOF 自建。
build_remote() {
    REMOTE=$(cat <<'REMOTE_EOF'
#!/system/bin/sh
# ---------------------------------------------------------------------------
# 层② 远端脚本：由层① 下发，运行于 adb shell / su 取得的 shell 身份下。
#   顶部 PARAM_BLOCK（21 个常量）与 MIRROR_SRC（9 组函数）由 build_remote
#   一次性拼接注入，层① 用同一份 MIRROR_SRC eval 定义，无占位符、无双路径。
# ---------------------------------------------------------------------------
# PROCMON_BLOCK_SLOT
_warm_grp 'D 远端启动'
# 【环境缓存】procmon_env 落盘复用 CLK / NCPU / MemTotal / PAGESZ，省掉
#   每次会话的探测进程；坏值自动重建，MemTotal 每帧仍由 /proc/meminfo
#   实读覆盖，缓存值只作双重兜底。
ENVF=""   # 等 TMPD 定下来再赋值

# 【D1 口径订正】帧周期只由 M 的绝对网格 T0+n×ITV_US 决定，W 不自己
#   sleep 累加周期、不追欠账、不自行重锚；旧自补偿式周期机制已整块删除。
#   小数 sleep 仅用于「_ck_precise 精确抵达前粗睡」与「邮箱 1ms 细轮询」，
#   是这两个实现手段的前置条件，不是帧周期来源。
_SLEEP_FRAC=1
sleep 0.001 2>/dev/null || _SLEEP_FRAC=0
if [ "$_SLEEP_FRAC" -eq 1 ]; then
    _warm D1 细粒度等待 OK 'sleep 支持小数秒（粗睡 / 1ms 邮箱轮询用；帧周期由 M 绝对网格决定）'
else
    _warm D1 细粒度等待 失败 'sleep 不支持小数秒'
    _warm_why 致命 本次会话 '精确抵达前粗睡与 1ms 细轮询需要小数 sleep；本设备不具备，不进入监测循环'
fi
# 【采样时源·D10】PREV_UP 是上一帧的 /proc/uptime 第一字段，awk 用
#   `dt = up_c - up_p` 算 CPU 环比；首帧或 dt<0.01 / >60 时用 dt_fb
#   常量。它只影响 CPU 数值的除数，与帧输出时刻完全解耦。
PREV_UP=""
_DT_FB=$INTERVAL

FIRST=1
# CR / NL / TAB 在循环外算一次，每轮不再产生命令替换 fork。
CR=$(printf '\r')          # 循环外算一次，省掉每轮一次命令替换
NL='
'                        # 字面换行：纯参数展开拆行用，不依赖 tr/sed
_round=0

# 【邮箱目录】M↔W 的 CMD / ACK 是普通文件，与双缓冲、env、uidmap、
#   STAT/WARN/DIED 一起放 TMPD（D2 已用 `: >` 真探针验证可写普通文件）。
#   不再需要 mknod、不再有候选目录探测：/sdcard 的 FUSE 与 SELinux 禁
#   fifo_file:create 的设备同样能跑，这是邮箱改用普通文件的全部理由。

# 快照与基线的落盘目录：优先脚本目录，逐级回退到可写目录。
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
    printf 'PROCMON 警告：常见目录都不可写，快照改放当前目录\n' >&2
    _warm D2 快照目录 降级 '常见目录都不可写，快照改放当前目录'
    _warm_why 受限 快照位置 '当前目录可能更慢或只读；双缓冲仍工作，CPU 环比不丢'
elif [ "$TMPD" != "$TMPD_PREF" ]; then
    printf 'PROCMON 提示：脚本目录不可用，快照改用 %s\n' "$TMPD" >&2
    _warm D2 快照目录 降级 "脚本目录不可用，快照改用 $TMPD"
    _warm_why 无碍 快照位置 '只改落盘位置，双缓冲与采集口径不变'
else
    _warm D2 快照目录 OK "首选目录 $TMPD_PREF 可写（普通文件）；CMD/ACK 邮箱为同目录普通文件，无需 mknod"
fi

# 环境缓存读写：命中且字段合法就复用，否则重建。
ENVF="$TMPD/procmon_env"
# 【NAME 拼流哨兵】3 字节 NUL+DEL+NUL，一次 cat 多 cmdline + 一次 tr；
#   层③ awk 按 \001\177\001 切记录。建不出来则 TSEP 为空、awk 自动回退。
TSEP="$TMPD/procmon_nul_sep"
printf '\000\177\000' > "$TSEP" 2>/dev/null || TSEP=""
# 【USER 名表缓存】uid→名字由层③ awk 落盘，跨帧/跨会话复用；
#   只有新 uid 出现或缓存缺行时才重跑 ps / ls / passwd 三个来源。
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
    _warm D3 环境参数 修复 "procmon_env 重建（CLK=$CLK NCPU=$NCPU Mem=$MEMTOTAL KB PAGESZ=$PAGESZ）"
    _warm_why 无碍 启动耗时 '多 3 次探测进程；MemTotal 每帧由 /proc/meminfo 实读覆盖，缓存值不参与 MEM'
else
    _warm D3 环境参数 OK "procmon_env 复用（CLK=$CLK NCPU=$NCPU Mem=$MEMTOTAL KB PAGESZ=$PAGESZ）"
fi

# 【文件布局】F_A / F_B 是逐帧交替的双缓冲基线（上一帧的 pid→ticks 等
#   7 字段，落盘才省往返）；F_PROG 是层③ awk 程序，首行版本戳 + 末行
#   `# PROCMON_ENGINE_END` 哨兵，完好则复用、否则自建。
F_A="$TMPD/procmon_$$.a.tmp"        # 双缓冲基线 A/B，落盘才省往返
F_B="$TMPD/procmon_$$.b.tmp"
F_PROG="$TMPD/procmon_engine.awk"
TAB=$(printf '\t')                     # 循环外算一次，每轮不再命令替换

# 【时钟文件】CMD / ACK 是 M→W 与 W→M 的两条普通文件邮箱，用 .tmp+mv
#   原子替换写入、按单调递增 seq 去重；STAT / WARN / DIED 同为普通文件。
#   全部挂 TMPD，文件名统一带 $$，_clk_cleanup 按 PID 清本会话或已消失
#   进程的残留。M 是 W fork 的子进程，父子共享同一目录，无需 mknod。
CLK_CMD="$TMPD/procmon_clk_$$.cmd"
CLK_ACK="$TMPD/procmon_clk_$$.ack"
CLK_STAT="$TMPD/procmon_clk_$$.stat"
CLK_WARN="$TMPD/procmon_clk_$$.warn"
CLK_DIED="$TMPD/procmon_clk_$$.died"   # M 退出前留死因，W 收口时读出
CLK_PID=""
# 【邮箱轮询参数】层② 局部常量，不参与层① 决策，故不进 PARAM_BLOCK。
#   GO 的接收延迟不进相位（采集提前量已吸收），用 5ms 粗轮询省 fork；
#   PAINTGO / ACK / READY / DONE 用 1ms，其中 PAINTGO→写屏直接决定相位。
#   粗睡目标：M 等 READY / W 等 GO 用「预期时刻 − CLK_MBX_GUARD」；
#   W 等 PAINTGO 用「Tn−r̂ + CLK_PG_LATE」（M 写完消息后再读）。先
#   _ck_precise 咬住，醒来首次 read 直取，1ms sleep 轮询仅兜底；超时 =
#   sleep 次数×间隔，不依赖 date fork。忙等参数保留但全部传 0（实测会
#   饿死 M 的 date fork，把 σ 从 6.5ms 推到 7.6~22.8ms）。
CLK_POLL_FINE=0.001
CLK_POLL_GO=0.005
CLK_MAX_GO=300          # 5ms × 300 = 1.5s，W 等 GO 超时（M 猝死检测）
CLK_MAX_FINE=1200       # 1ms × 1200 = 1.2s，M 等 ACK / READY / DONE
CLK_MAX_PG=700          # 1ms × 700 = 0.7s，W 等 PAINTGO
CLK_MBX_GUARD=20000     # 粗睡提前量 us：M 等 READY / W 等 GO
CLK_PG_LATE=3000        # W 等 PAINTGO 的粗睡目标 = Tn−r̂+本值（M 写完消息后再读）
_WARM_ANOM=""
_WARM_N=0
_clk_broken=0
CLK_SRC=""
CLK_N=6
# 【时钟常量】ITV_US 网格周期、CLK_L 放行提前量 r̂ 初值、CLK_DEAD 死区、
#   CLK_GUARD 粗睡余量；跳变阈值与 GO 提前量上下限也在此注入。
CLK_L=$CLK_L0

# 时源工具·去掉前导零，避免 $(( )) 把 08 当非法八进制。
_ck_ltrim0() {
    _ck_z=$1
    while :; do case "$_ck_z" in 0*) _ck_z=${_ck_z#0};; *) break;; esac; done
    [ -n "$_ck_z" ] || _ck_z=0
}
# 时源工具·取当前时刻填入 _US：date6 / date3 拆成「秒低 3 位×1e6 +
#   微秒」的 9 位循环轴，uptime 走小数位归一；mksh 32 位装不下 16 位
#   整数，全程只做字符串裁剪与小范围算术。失败置 _US 空并返回 1。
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
# 时源工具·两个循环轴读数之差，跨 1000s wrap 时归一到 ±5e8us，结果放 _CK_D。
_ck_diff() {
    _CK_D=$(( $2 - $1 ))
    [ "$_CK_D" -gt 500000000 ] && _CK_D=$(( _CK_D - 1000000000 ))
    [ "$_CK_D" -lt -500000000 ] && _CK_D=$(( _CK_D + 1000000000 ))
}
# 时源工具·整数微秒转小数秒 sleep；前置探测已保证支持小数 sleep。
_ck_sleep_us() {
    _ck_rem=$1; [ "$_ck_rem" -gt 0 ] || return 0
    _ck_s=$(( _ck_rem / 1000000 )); _ck_f=$(( _ck_rem % 1000000 ))
    _ck_fs=$(printf '%06d' "$_ck_f")
    if [ "$_ck_s" -gt 0 ]; then sleep "$_ck_s.$_ck_fs"; else sleep "0.$_ck_fs"; fi
}
# 时源工具·精确抵达目标：粗睡到目标前 CLK_GUARD us，再用 _ck_now 忙等
#   最多 40 次咬住；耗尽置 _CK_MISS=1，由 M 并入 WARN，不再静默返回。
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
# 【邮箱·写】普通文件 + 单调递增 seq + .tmp/mv 原子替换。写方单实例
#   （CMD 只由 M 写、ACK 只由 W 写），故 .tmp 不会互相覆盖；mv 是同目录
#   rename，读方每次重新 open，永远看不到半截消息。
_mbx_send() {
    _mb_f=$1; _mb_seq=$2; shift 2
    printf '%s %s\n' "$_mb_seq" "$*" > "$_mb_f.tmp" 2>/dev/null || return 1
    mv -f "$_mb_f.tmp" "$_mb_f" 2>/dev/null || return 1
    return 0
}
# 【邮箱·读】等待 seq 大于 _mb_last 的新消息：
#   ① _mb_at 非空时先 _ck_precise 粗睡咬住目标（循环轴 us）；
#   ② 可选「先纯忙等 _mb_spinmax 次再 sleep 轮询」；实测 600 次忙等会
#      饿死 M 的 date fork（σ 反升到 7.6~22.8ms），故当前全部传 0，
#      相位精度改由「粗睡到消息应已写好之后 + 首次 read 直取」保证。
#   ③ seq 未变 = 文件里仍是已消费的旧消息，跳过（防粘包/防重复放行）；
#   ④ 令牌不符或 sleep 次数超过 _mb_max → 返回 1 并置 _MBX_ERR，
#      由调用方走 _ck_die / _clk_abort，不静默放行、不误把旧帧当新帧。
#   忙等阶段不计入超时（_mb_i 只在 sleep 分支递增），故超时上界不变。
#   成功置 _MBX_SEQ / _MBX_TOK / _MBX_REST（载荷原样，调用方自行拆字段）。
_mbx_wait() {
    _mb_f=$1; _mb_tok=$2; _mb_last=$3; _mb_at=$4; _mb_sleep=$5; _mb_max=$6
    _mb_spinmax=${7:-0}
    _MBX_ERR=""
    if [ -n "$_mb_at" ]; then
        _ck_precise "$_mb_at" || { _MBX_ERR='粗睡打点失败（时源不可用）'; return 1; }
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
                       _MBX_ERR="令牌校验失败（期望 $_mb_tok，收到 $_mb_t）"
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
    _MBX_ERR="轮询超时（$_mb_max×$_mb_sleep，对端未写新消息）"
    return 1
}
# 【出口契约·握手失败】W 侧任一邮箱读 / 写 / 打点失败都给出
#   「哪一段断了 + 致命度 + 影响对象」并置 _clk_broken；M 侧死因从
#   CLK_DIED 读出一并拼进诊断。while 末尾 _clear 后 exit 70，让层①
#   打 F1「监控已中断」而不是误报「用户主动中断」。
_clk_abort() {
    # 【幂等】同一会话只诊断一次：多个握手出口或信号重入都收口到第一条
    #   死因，避免 D11 失败卡 + why 往 _WARM_ANOM 累积两份。
    [ "${_clk_broken:-0}" -eq 1 ] && return 0
    _clk_broken=1
    _cm=""
    [ -s "$CLK_DIED" ] && read -r _cm 2>/dev/null < "$CLK_DIED"
    if [ -n "$_cm" ]; then
        _cm_msg="时钟握手中断：$1（M 侧原因：$_cm）"
    else
        _cm_msg="时钟握手中断：$1（M 未留死因：SIGKILL / 系统回收 / .died 不可写；pid=${CLK_PID:-?}）"
    fi
    _warm D11 外源模块 失败 "$_cm_msg"
    _warm_why 致命 外源模块 '外源时钟链路断开；本轮监测终止，1s 后由主循环自动重连'
    _clk_broken=1
}
# M 退出前留一行具体死因；W 的 _clk_abort 读出。轮询超时 / 令牌不符 / 邮箱不可写都走这里。
_ck_die() { printf '%s\n' "$1" > "$CLK_DIED" 2>/dev/null; }

# 【M·外源时钟进程】独立后台进程，stdout/stderr 全关，只通过 CMD/ACK
#   两条普通文件邮箱指挥 W。每帧：
#     ① 按 Tn−lead 精确抵达后写 GO（t_emit，附本帧 r̂ 供 W 粗睡），lead
#        按上一帧 proc 快升慢降自适应，夹在 [250000, 400000]us；
#     ② 读 ACK 打 t_ack，读 READY 得采集耗时 proc；
#     ③ 用 /proc/uptime 单调轴对照墙钟轴：两轴「相邻帧增量之差」超
#        CLK_JUMP_US 才确证 REALTIME 被改表 → 告警并在帧末重锚网格；
#        |t_emit−GO| 大只说明精确抵达没咬住（粗睡 / 忙等偏差），不判改表、
#        不重锚，避免真机上每帧误报且网格跟着误差跑；
#     ④ 精确等到 Tn−r̂ 写 PAINTGO，读 DONE 得 t_paint；
#     ⑤ 派生 err = t_paint−Tn、RTT = t_ack−t_emit、proc = t_ready−t_recv；
#        |err| 超死区才用 0.3r̂+0.7(放行→写屏) 一阶预测更新 r̂；
#     ⑥ STAT 落盘 9 字段；WARN 只写固定「告警类别」（逐帧数值明细在
#        STAT 9 字段里查），同类不重复写，正常帧零 truncate。
#   GO 写入后必须等 W 回 ACK 才会继续写 PAINTGO，故 CMD 邮箱里不会
#   出现「GO 未读就被覆盖」；ACK 邮箱同理（M 消费 ACK 后 W 才写 READY）。
#   M 侧各出口都写一条死因后退出（含 5 段令牌/帧号/载荷校验与轮询超时）；
#   W 的 GO / PAINTGO 读取与校验失败统一由 _clk_abort 收口。
_ck_monitor() {
    exec >/dev/null 2>&1
    _ck_now || { _ck_die '初始打点失败（时源不可用）'; exit 1; }
    _ck_Tn=$_US
    _ck_lead=$CLK_LEAD_MIN
    _ck_pe=0
    _ck_wlast=""
    _ck_prev_emit=""     # 上帧 GO 打点（墙钟轴 / date）
    _ck_prev_mono=""     # 上帧 GO 打点（单调轴 / proc uptime）
    _ck_cseq=0          # CMD 邮箱：M 写，每条 +1
    _ck_aseq=0          # ACK 邮箱：M 已消费的最后 seq
    while :; do
        _ck_Tn=$(( (_ck_Tn + ITV_US) % 1000000000 ))
        _ck_jump=""
        _ck_reanchor=""
        _ck_GO=$(( _ck_Tn - _ck_lead ))
        [ "$_ck_GO" -lt 0 ] && _ck_GO=$(( _ck_GO + 1000000000 ))
        _ck_precise "$_ck_GO" || { _ck_die 'GO 精确抵达失败（时源不可用）'; break; }
        _ck_m1=${_CK_MISS:-0}
        _ck_now || { _ck_die 'GO 打点失败（时源不可用）'; break; }
        _ck_emit=$_US
        # 单调参照：临时切 /proc/uptime 轴读一次，与墙钟轴同用 1000s 循环。
        #   两轴相邻帧增量之差超阈值 = 墙钟被改表；读不到则本帧不判改表，
        #   宁可不报也不把「粗睡/忙等没咬住」误报成改表。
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
                _ck_jump="时源跳变，网格已重锚"
            fi
        fi
        _ck_prev_emit=$_ck_emit
        _ck_prev_mono=$_ck_mono
        _ck_cseq=$(( _ck_cseq + 1 ))
        _mbx_send "$CLK_CMD" "$_ck_cseq" GO "$_ck_emit" "$_ck_Tn" "$CLK_L" \
            || { _ck_die 'GO 写入 CMD 邮箱失败'; break; }
        _mbx_wait "$CLK_ACK" ACK "$_ck_aseq" "" "$CLK_POLL_FINE" "$CLK_MAX_FINE" 0 \
            || { _ck_die "ACK 读取失败（$_MBX_ERR）"; break; }
        _ck_aseq=$_MBX_SEQ
        set -f; set -- $_MBX_REST; set +f
        _ck_recv=$1; _ck_Tn2=$2
        [ "$_ck_Tn2" = "$_ck_Tn" ] || { _ck_die "ACK 帧号校验失败（发 $_ck_Tn / 回 $_ck_Tn2）"; break; }
        case "$_ck_recv$_ck_Tn2" in ''|*[!0-9]*) _ck_die 'ACK 载荷非数字'; break ;; esac
        _ck_now || { _ck_die 'ACK 打点失败（时源不可用）'; break; }
        _ck_ack=$_US                                                  # ③ t_ack
        # READY 粗睡到 Tn−r̂−GUARD 再 1ms 细轮询：采集波动全被这段等待吸收。
        _ck_rdy_at=$(( _ck_Tn2 - CLK_L - CLK_MBX_GUARD ))
        [ "$_ck_rdy_at" -lt 0 ] && _ck_rdy_at=$(( _ck_rdy_at + 1000000000 ))
        _mbx_wait "$CLK_ACK" READY "$_ck_aseq" "$_ck_rdy_at" "$CLK_POLL_FINE" "$CLK_MAX_FINE" 0 \
            || { _ck_die "READY 读取失败（$_MBX_ERR）"; break; }
        _ck_aseq=$_MBX_SEQ
        set -f; set -- $_MBX_REST; set +f
        _ck_ready=$1
        case "$_ck_ready" in ''|*[!0-9]*) _ck_die 'READY 载荷非数字'; break ;; esac
        _ck_PG=$(( _ck_Tn2 - CLK_L ))
        [ "$_ck_PG" -lt 0 ] && _ck_PG=$(( _ck_PG + 1000000000 ))
        _ck_precise "$_ck_PG" || { _ck_die 'PAINTGO 精确抵达失败（时源不可用）'; break; }
        _ck_miss=$(( ${_ck_m1:-0} + ${_CK_MISS:-0} ))
        _ck_now || { _ck_die 'PAINTGO 打点失败（时源不可用）'; break; }
        _ck_pgemit=$_US
        _ck_cseq=$(( _ck_cseq + 1 ))
        _mbx_send "$CLK_CMD" "$_ck_cseq" PAINTGO \
            || { _ck_die 'PAINTGO 写入 CMD 邮箱失败'; break; }
        _mbx_wait "$CLK_ACK" DONE "$_ck_aseq" "" "$CLK_POLL_FINE" "$CLK_MAX_FINE" 0 \
            || { _ck_die "DONE 读取失败（$_MBX_ERR）"; break; }
        _ck_aseq=$_MBX_SEQ
        set -f; set -- $_MBX_REST; set +f
        _ck_paint=$1; _ck_recv2=$2
        [ "$_ck_recv2" = "$_ck_recv" ] || { _ck_die "DONE 帧号校验失败（ACK recv=$_ck_recv / DONE recv=$_ck_recv2）"; break; }
        case "$_ck_paint$_ck_recv2" in ''|*[!0-9]*) _ck_die 'DONE 载荷非数字'; break ;; esac
        _ck_diff "$_ck_Tn2"    "$_ck_paint"; _ck_err=$_CK_D           # 相位误差 err = t_paint − Tn
        _ck_diff "$_ck_emit"   "$_ck_ack";   _ck_RTT=$_CK_D           # 往返 RTT = t_ack − t_emit
        _ck_diff "$_ck_recv"   "$_ck_ready"; _ck_proc=$_CK_D         # 采集耗时 proc = t_ready − t_recv
        _ck_diff "$_ck_pgemit" "$_ck_paint"; _ck_pg=$_CK_D            # 放行→写屏，喂给 r̂ 一阶预测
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
        # 【E4 不刷屏】WARN 只写固定告警类别：原文案嵌逐帧变化的
        #   _ck_err/_ck_proc/_ck_RTT 或跳变微秒数，内容比对去重全失效，
        #   M 每帧写、W 每帧打 E4 降级。数值明细仍全量在 STAT 9 字段。
        _ck_wnew=""
        if [ -n "$_ck_jump" ]; then
            _ck_wnew="$_ck_jump"
        elif [ "$_ck_proc" -gt 240000 ] || [ "$_ck_RTT" -gt 100000 ] || \
             [ "$_ck_ae" -gt 15000 ] || [ "${_ck_miss:-0}" -gt 0 ] || \
             [ "${_ck_ja:-0}" -gt "$CLK_JUMP_US" ]; then
            _ck_wnew="相位偏差超阈值（明细见 STAT）"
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
# 【按 PID 清理】删本会话（PID=$$）、/proc 已消失、或 /proc/<PID>/stat
#   状态为 Z（zombie，父进程未 wait）的历史残留；活着的其它实例文件
#   保留，避免重连窗口里误删对方邮箱。CMD/ACK 邮箱、它们的 .tmp、
#   STAT/WARN/DIED 与 .stat.tmp 全是同一 glob 下的普通文件，一次覆盖。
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
# 退出清理：删双缓冲基线、终止并回收 M、按 PID 清理邮箱与时钟文件。
#   【关键】不挂 EXIT trap —— 命令替换子 shell 执行 trap 0 会删掉基线，
#   CPU 环比与黄色环比永久失效；信号 trap 独家负责清理。
_clear() {
    # 【幂等】信号重入直接返回，不重复 kill/wait 同一个 M；保留 CLK_PID
    #   供 _clk_abort 的诊断文案读 pid（置空会退化成 '?'）。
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
    _warm D4 引擎文件 OK '版本戳/末行哨兵双校验通过，复用'
else
    _warm D4 引擎文件 降级 '缺失/旧版/半截，从内嵌 AWK_EOF 副本自建'
    _warm_why 无碍 引擎来源 '与层① sed 抽出的副本逐字一致；采集逻辑不变'
fi
if [ "$_fp_ok" -eq 0 ]; then
printf '# PROCMON_ENGINE_VER=%s\n' "$ENGINE_VER" > "$F_PROG"
# ---------------------------------------------------------------------------
# 层③ awk 程序：输入是 /proc/[0-9]*/stat 路径列表（或 shell
#   采集的降级行），输出是 `@D 诊断首行 + 表头 + Top 行`。
#   只读 /proc 与少量系统文件；rc 非 0 时由层② 命令替换内部诊断上屏，
#   stderr 不混进 OUT。stdout 只出纯数据，状态归 rc、内容归 OUT。
# ---------------------------------------------------------------------------
cat <<'AWK_EOF' >> "$F_PROG"
        function abs(x) { return x < 0 ? -x : x }
# BEGIN：定义 NUL / SEP / 颜色序列；从 /proc/meminfo 实读 MemTotal
#   覆盖注入值；读 /proc/stat 的总 ticks；从上一帧基线文件恢复
#   pid→(utime,stime,cpu,mem,score,start)；把本帧总 ticks 写进 curf
#   首行 @T，供下一帧做系统级 Δt。
#   源码编译 one-true-awk 下 sprintf("%c",0) 返回空串，故 NUL 不可靠，
#   first_sep() 会跳过 index 快路径改走逐字符扫描；SEP / esc 用 \ddd
#   字面量，length(esc)==1 才启用颜色。
        BEGIN {
            NUL = sprintf("%c", 0)
            SEP = "\001"
            esc = "\033"
            if (user_w + 0 < 4) user_w = 18   # 注入缺失时回退到 USER_W=18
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
# 主记录：awk 模式用 getline 直接读 stat 文件（C 级 open，零 fork）；
#   shell 模式读「路径<TAB>stat 行」。解析 comm 括号时扫描所有 `) `，
#   取最后一个后接状态字母的位置，避开进程名里的右括号。
            if (mode == "awk") {
                statf = $0
                dir = substr(statf, 1, length(statf) - 5)   # 去掉尾部 "/stat"，零正则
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

# CPU：优先用系统总 ticks 差 dtk 归一化（dtk ≥ ncpu 且 < tot_c 时
#   cpu = (du+ds)/dtk×100）；否则退回采样时源 dt = up_c−up_p，越界用
#   dt_fb，再除以 CLK_TCK×dt×NCPU。u/st=stat 字段14/15、RSS=stat 字段24；
#   主脚本不读 statm（自监视脚本为独立诊断口径，读 statm 第2字段，同源）。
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

# 判定：红 = CPU≥EXT_CPU 或 MEM≥EXT_MEM（整行 6 字段全红）；
#   黄 = 未红且 CPU>WARN_CPU 或 MEM>WARN_MEM 时，某列环比变化率
#   严格 > REL_PCT 才只该列黄。首帧不判环比。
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

# 把本帧 7 字段写进 curf 作为下一帧基线；Top 用插入排序维护 SCORE 前 N 行。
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
# NUL 定位：优先 index(NUL)，不可靠时逐字符扫描控制字符兜底。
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
# 读 /proc/PID/cmdline，取首个 NUL 之前的 argv0；首字节即 NUL 视为 zombie/内核线程。
        function proc_arg0(pid,   f, line, z) {
            f = "/proc/" pid "/cmdline"
            line = ""
            if ((getline line < f) > 0) {
                close(f)
                z = first_sep(line)
                if (z == 1) line = ""                 # 首字节即 NUL：zombie / 内核线程
                else if (z > 1) line = substr(line, 1, z - 1)
            } else close(f)
            return line
        }
# 读 /proc/PID/status 的 Uid: 第二字段，作为 USER 映射输入。
        function proc_uid(pid,   f, ln, a) {
            f = "/proc/" pid "/status"
            a[1] = ""; a[2] = ""
            while ((getline ln < f) > 0) {
                if (ln ~ /^Uid:/) { split(ln, a, /[ \t]+/); break }
            }
            close(f)
            return (a[2] == "") ? "" : a[2]
        }
# USER：每帧现算。10000..19999 → u{userId}_a{appId-10000}；
#   90000..99999 → u{userId}_i{appId-90000}；其余 uid 先查 ps / ls -ld
#   / passwd 得到名字再归一重加 userId。
        function uid_name(u,   q, ap, n) {
            if (u == "") return "-"
            u = u + 0
            q = int(u / 100000); ap = u - q * 100000
            if (ap >= 10000 && ap <= 19999) return "u" q "_a" (ap - 10000)
            if (ap >= 90000 && ap <= 99999) return "u" q "_i" (ap - 90000)
            n = UN[ap]
            if (n == "") return "" u
            sub(/^u[0-9]+_/, "", n)          # ps 可能已带 u1_，归一后重加 userId
            return "u" q "_" n
        }
# 定宽截断：超宽取前 w-1 字符 + '+'。仅用于 USER 列定宽与 NAME 的
#   两级降级托底（argv0 / [comm]）；拼流主路径 nm_s = nm 原样输出，
#   不按 NAME_MAX 截断，末列零宽。
        function fit(s, w) {
            if (length(s) > w) return substr(s, 1, w - 1) "+"
            return s
        }
# cmdline 经 toybox tr 把 NUL 等控制字符换成 SEP 后，还原完整参数串。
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
# END：解析 USER、批量取 cmdline、排版并输出表头与 Top 行。
        END {
# 列宽：PID 7 / CPU·MEM 6 / USER 18 / SCORE 按表头长 + 4；NAME 末列零宽。
            a_pid = 7; a_cpu = 6; a_mem = 6   # 两位小数需 6 宽（100.00）
            a_user = user_w + 0
            if (a_user < 4) a_user = 18       # 注入值异常时回退 18
            gap = "  "
            gap_ms = gap gap " "             # 5 空格：CPU/MEM 列宽 6 时对齐
            score_pad = 4
            s_head = "SCORE (CPU+MEM)/2"
            a_score = length(s_head) + score_pad
            hfmt = "%-" a_pid "s" gap "%-" a_user "s" gap "%" a_cpu "s" gap "%" a_mem "s" gap_ms "%-" a_score "s" gap "%s\n"
            arg0_hit = 0; arg0_fall = 0; n_r = 0

            if (tn > 0) {
# USER 名表缓存：先读回上帧/上会话的 uid→名字；坏行（无 TAB / 空名）跳过。
#   UOF[]（每帧从 /proc/PID/status 现算 Uid:）与 NEED[] 仍逐帧重建，
#   缓存只省掉 ps / ls / passwd 三个外部来源的 fork。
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
# 三个名字来源只在缓存缺项时才跑；跑完把完整 UN[] 覆盖回缓存，
#   下一帧 / 下一会话直接命中。新 uid 首次出现会自动触发一次重查。
                _miss = 0
                for (uap in NEED) if (!(uap in UN)) _miss = 1
                if (_miss) {
# USER 名来源①：ps -A -o PID,USER，只为非应用类 uid 取名字。
                    cmd = "{ ps -A -o PID,USER 2>/dev/null || " \
                          "ps -A -o PID=,USER= 2>/dev/null; } 2>/dev/null"
                    while ((cmd | getline unl) > 0) {
                        sub(/^[ \t]+/, "", unl)
                        nk = split(unl, una, /[ \t]+/)
                        if (nk < 2) continue
                        up = una[1] + 0; unm = una[2]
                        if (up == 0 || !(up in UOF)) continue   # 表头行 / 非本屏
                        uidx = UOF[up] + 0
                        uap = uidx - int(uidx / 100000) * 100000
                        if (uap >= 10000) continue             # 应用类 uid 现算，不查名字表
                        if (unm ~ /^[0-9]+$/) continue         # 只回数字 → 交给 ls -ld / passwd
                        if (unm ~ /^u[0-9]+_[ai][0-9]+$/) continue
                        UN[uap] = unm
                    }
                    close(cmd)
# USER 名来源②：ps 没覆盖到的 uid，用 ls -ld /proc/<pid> 的 owner 补。
                    _miss2 = 0
                    for (uap in NEED) if (!(uap in UN)) _miss2 = 1
                    if (_miss2) {
                        cmd = "ls -ld"
                        for (uap in NEED) cmd = cmd " /proc/" NEED[uap]
                        cmd = cmd " 2>/dev/null"
                        while ((cmd | getline unl) > 0) {
                            nk = split(unl, una, /[ \t]+/)
                            if (nk < 3) continue
                            unm = una[3]                       # 第 3 字段 = owner 名
                            path = una[nk]                     # 末字段 = /proc/<pid>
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
# USER 名来源③：遍历 6 个 passwd 路径补齐 vendor/system/odm 等分区名。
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

# NAME 主路径：一次 cat（最多 20 个 cmdline + 20 个哨兵文件）+ 一次 toybox
#   tr，把逐 PID 的 20 次 tr fork 降为 3 个（sh / cat / tr）。SET1 逐字节
#   列写 32 个 \ooo（0x00..0x1f），SET2 等长：\000→\001 作 argv 边界，
#   其余控制字符→'?'；awk 用一次 cmd|getline 取整条流，按 \001\177\001
#   切成 tn 条记录，逐条交 args_strip() 还原完整参数串（不按长度截断）。
# NAME 回退：哨兵建不出、记录数 ≠ tn+1、getline 失败或 sepfile 为空时，
#   自动走逐 PID tr 的旧路径，再由 proc_arg0() / [comm] 两级托底；
#   此时才用 fit(..., name_max) 截断，极端情况也不丢命令行。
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

# 逐行组装：cmdline 优先，空则 proc_arg0，再空则 [comm] 回退并计数。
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

# 上色：红整行 6 字段；否则按环比只给对应列黄；R 状态 NAME 加 '>' 反显。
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
# @D 首行报 cmdline 命中/回退行数，层② 剥离后转 E2 状态行；随后表头 + Top 行。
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
    _warm D5 采集通道 OK 'awk getline 快路径（主循环 glob+getline）'
else
    printf 'PROCMON 采集模式 shell（awk getline 不可用，已降级；耗时由 GO 提前量吸收，帧周期不变）\n' >&2
    _warm D5 采集通道 降级 'awk getline 不可用，改 shell 逐进程采集'
    _warm_why 受限 采集速度 '采集耗时上升，由 GO 提前量按 proc 自适应吸收；帧周期仍由 M 的绝对网格决定'
fi

# 【采集降级】awk getline 快路径不可用时，用 shell 逐文件读 stat 并
#   按 TAB 拼行；速度较慢但 CPU/MEM/NAME 口径与快路径完全一致。
_shell_collect() {
    for _pf in /proc/[0-9]*/stat; do
        _pd=${_pf%/stat}; _pid=${_pd##*/}
        case "$_pid" in ''|*[!0-9]*) continue ;; esac
        IFS= read -r _sl 2>/dev/null < "$_pf" || continue
        printf '%s\t%s\n' "$_pf" "$_sl"
    done
}

# 【NI 复核】层① 与层② 各有一份逐字相同的实现：只给本进程组的普通
#   进程设 NI=-20，跳过实时调度进程；每轮复核、状态签名不变则静默。




# 层② 启动优先级复核：层① 已打过正常确认，这里只做一次静默复核。

# 每轮优先级复核：状态签名不变则静默，降级立刻拉回。
# 【D6~D8】统计可读 /proc/PID/stat 数量，报 uid、采集模式、NCPU、CLK、内存与目录。
_ruid=$(id -u 2>/dev/null)
set +f
set -- /proc/[0-9]*/stat
_pn=$#
if [ "$_pn" -eq 0 ]; then
    printf 'PROCMON 警告：一个进程都读不到，当前 shell 身份可能不是 shell(2000)\n'
    _warm D6 进程可读 失败 '一个进程都读不到'
    _warm_why 致命 采集数据 '本帧无任何进程行；检查当前 shell 身份是否 shell(2000)'
else
    _warm D6 进程可读 OK "可读 /proc/PID/stat=$_pn 个"
fi

_nice20_group 1          # 层① 已打过正常确认，这里静默
if [ "${_n20_bad:-0}" -eq 0 ]; then
    _warm D7 远端优先 OK "本组 ${_n20_tot:-0} 个普通进程 NI=-20（实时 ${_n20_rt:-0} 个跳过）"
else
    _warm D7 远端优先 降级 "${_n20_bad}/${_n20_tot} 个普通进程未到 -20"
    _warm_why 受限 调度优先级 'renice 可能受限；每轮复核立刻拉回，采集/排版/周期不变'
fi
_warm D8 就绪规模 OK "uid=$_ruid 模式=$COLLECT P=$_pn Top=$TOPN NCPU=$NCPU CLK=$CLK Mem=${MEMTOTAL}KB 目录=$TMPD"

# 【D9 时钟时源】优先级 date +%s%6N（1us）→ +%s%3N（1ms）→
#   /proc/uptime（10ms）。按真实读数长度判合法性，CLK_SRC / CLK_N
#   决定 _ck_now 的裁剪方式。三者都无则后面 rc=71 终止会话。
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
    date6)  _warm D9 时钟时源 OK 'toybox date +%s%6N，1us 分辨率（CLOCK_REALTIME）' ;;
    date3)  _warm D9 时钟时源 降级 'date +%s%3N，1ms 分辨率'
            _warm_why 受限 时钟时源 '微秒源不可用；实测帧间隔 σ≈3.2ms、相位误差均值≈1.5ms，与 1us 源相当' ;;
    uptime) _warm D9 时钟时源 降级 '/proc/uptime，10ms 粒度（小数位按长度归一）'
            _warm_why 受限 时钟时源 '无 %N 时源；实测帧间隔 σ≈7.6ms（1us 源 3.3ms），相位误差均值≈2.3ms、峰值 10ms' ;;
    *)      _warm D9 时钟时源 失败 '无可用微秒/毫秒时源'
            _warm_why 致命 时钟时源 '外源时钟无时源，不进入监测循环' ;;
esac
# 【D10 采样时源】真读一次 /proc/uptime，按小数位报出 CPU Δt 粒度；
#   读不到则降级并说明「Δt 恒用 dt_fb，帧时刻不受影响」。
_su=""
if read -r _su _su_rest 2>/dev/null < /proc/uptime; then
    _su_f=${_su#*.}; [ "$_su_f" = "$_su" ] && _su_f=""
    case "$_su_f" in ''|*[!0-9]*) _su_f=0 ;; esac
    case ${#_su_f} in
        0|1|2) _su_desc='10ms' ;;
        3)     _su_desc='1ms' ;;
        *)     _su_desc="10^-${#_su_f}s" ;;
    esac
    _warm D10 采样时源 OK "/proc/uptime 可读，CPU Δt 粒度 ${_su_desc}；dt_fb=${_DT_FB}s（首帧/越界时），与帧时刻解耦"
else
    _warm D10 采样时源 降级 '/proc/uptime 不可读'
    _warm_why 受限 采样时源 'CPU 环比 Δt 恒用 dt_fb 常量；CPU 数值不再反映实测间隔，帧时刻不受影响'
fi
# 【前置硬门槛】时源 / 细粒度等待 / 邮箱目录可写三者任一不满足即
#   D11 失败 + 致命 why + exit 71，不进监测循环、零出表；不以任何其它
#   周期机制顶替。邮箱是普通文件，不调用 mknod：真探针写一条 INIT 并
#   .tmp+mv 原子替换、读回校验，/sdcard FUSE 与 SELinux 禁 fifo_file:
#   create 的设备同样通过（这正是邮箱改用普通文件的原因）。
if [ -z "$CLK_SRC" ] || [ "$_SLEEP_FRAC" -ne 1 ]; then
    _warm D11 外源模块 失败 '时钟前置条件不满足，不启动 M（无时源 / 无细粒度等待）'
    _warm_why 致命 外源模块 '本设备不提供 0.5s 帧输出，不降级到任何其它周期机制'
    _clear
    exit "$CLK_NOSRC_RC"
fi
_clk_cleanup
if ! _mbx_send "$CLK_CMD" 0 INIT probe || \
   ! read -r _mb_pseq _mb_ptok _mb_prest 2>/dev/null < "$CLK_CMD" || \
   [ "$_mb_pseq" != 0 ] || [ "$_mb_ptok" != INIT ] || \
   ! : > "$CLK_ACK" 2>/dev/null; then
    _warm D11 外源模块 失败 "CMD/ACK 邮箱不可写（普通文件）：$TMPD"
    _warm_why 致命 外源模块 '邮箱需在该目录写 .tmp 并 mv；本设备不提供 0.5s 帧输出，不降级到任何其它周期机制'
    _clear
    exit "$CLK_NOSRC_RC"
fi
rm -f "$CLK_CMD" 2>/dev/null      # 探针消费掉，让 W 从「无消息」等起
# 【D11~D13】启动 M，回报邮箱五段握手、网格周期、r̂ 死区与 GO 提前量范围。
( _ck_monitor ) &
CLK_PID=$!
_warm D11 外源模块 OK "M 已启动 pid=$CLK_PID，独立时钟域（同机共享 CLOCK_REALTIME）；CMD/ACK 普通文件邮箱 $TMPD（无需 mknod）"
_warm D12 时钟同步 OK '邮箱五段握手：GO/ACK/READY/PAINTGO/DONE（seq 去重 + 令牌/帧号/载荷校验），4 时刻全部回报'
_warm D13 帧相位 OK "输出网格 ${ITV_US}us，启动 r̂=${CLK_L}us，死区 ${CLK_DEAD}us，GO 提前量 ${CLK_LEAD_MIN}~${CLK_LEAD_MAX}us 自适应；PAINTGO 前 1ms 细轮询"

# 【W·主循环】帧时刻全部由 M 决定：轮首等 GO，轮中回报 READY 等
#   PAINTGO，轮尾回报 DONE。本循环不算下一帧、不追欠账；等待由
#   _mbx_wait 的「粗睡 + 细轮询」完成，不是自己 sleep 一个周期。
_ck_cseq=0
_ck_aseq=0
_ck_go_at=""
while :; do
# 轮首：等 GO 得 t_emit / Tn / 本帧 r̂，立刻打 t_recv 并回 ACK。
#   首帧无粗睡目标；之后按上一帧 Tn 预估 GO 最早时刻（lead 上限）提前
#   GUARD 粗睡，再 5ms 粗轮询。GO 接收延迟不进相位，采集提前量已吸收。
    _mbx_wait "$CLK_CMD" GO "$_ck_cseq" "$_ck_go_at" "$CLK_POLL_GO" "$CLK_MAX_GO" 0 \
        || { _clk_abort "GO 读取失败（$_MBX_ERR）"; break; }
    _ck_cseq=$_MBX_SEQ
    set -f; set -- $_MBX_REST; set +f
    _ck_emit=$1; _ck_Tn=$2; _ck_l=$3
    case "$_ck_emit$_ck_Tn$_ck_l" in ''|*[!0-9]*) _clk_abort 'GO 载荷非数字'; break ;; esac
    _ck_now || { _clk_abort '收令打点失败（时源不可用）'; break; }
    _ck_recv=$_US
    _ck_aseq=$(( _ck_aseq + 1 ))
    _mbx_send "$CLK_ACK" "$_ck_aseq" ACK "$_ck_recv" "$_ck_Tn" \
        || { _clk_abort 'ACK 回报失败（邮箱不可写）'; break; }
    _round=$((_round + 1))
# 轮首取异常摘要快照（与 OUT 是否为空无关），置 _WARM_SHOWN /
#   _E_SHOWN；重放与 E 组延迟到第一次真正清屏那一帧，首帧失败也不丢。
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
    # 【nice 复核节流】首帧必查，之后每 10 帧（5s）一次；发现未到 -20
    #   的进程时只追加 2 帧连续复核（有界，不因 renice 长期受限而退化成
    #   每帧全扫）。_n20_scan 要遍历整个 /proc，是全帧最贵的重复动作。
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
# 每轮一次采集：glob 出 /proc/[0-9]*/stat 交给层③ awk，双缓冲
#   PREV_FILE / CUR_FILE 逐帧交替；awk rc 非 0 在命令替换内部诊断到
#   stderr，不把状态混进 OUT 内容。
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
            printf '  [E1] 首帧计算：失败  awk rc=%d\n        └ 【致命｜对本帧：保留上一帧；0=正常 127=命令缺失 2=语法错 141=SIGPIPE】\n' \
                "$_awk_rc" >&2
        fi
    )

# 剥离 @D 诊断首行（纯参数展开，零 fork），取命中/回退计数供 E2。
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

# 轮中：OUT 已在手但绝不先写屏 —— 回报 READY（t_ready），再等 M 在
#   Tn−r̂ 写来的 PAINTGO。W 用 GO 附带的本帧 r̂ 直接睡到 Tn−r̂+3ms
#   （M 写完消息之后），醒来首次 read 直取；1ms sleep 轮询只兜底偶发写晚。
#   采集耗时波动全吸收在这次等待里，不传导到 t_paint。
    _ck_now || { _clk_abort 'READY 打点失败（时源不可用）'; break; }
    _ck_aseq=$(( _ck_aseq + 1 ))
    _mbx_send "$CLK_ACK" "$_ck_aseq" READY "$_US" \
        || { _clk_abort 'READY 回报失败（邮箱不可写）'; break; }
    # 不再提前 20ms 轮询：M 在 Tn−r̂ 精确抵达后还要 _ck_now + mv（约 1~3ms），
    # 故 W 直接睡到 Tn−r̂+CLK_PG_LATE，醒来首次 read 就拿到 PAINTGO；
    # 轮询只兜底 M 偶发写晚的帧。这消除了 sleep 轮询抖动对 t_paint 的传导。
    _ck_pg_at=$(( _ck_Tn - _ck_l + CLK_PG_LATE ))
    [ "$_ck_pg_at" -lt 0 ] && _ck_pg_at=$(( _ck_pg_at + 1000000000 ))
    _mbx_wait "$CLK_CMD" PAINTGO "$_ck_cseq" "$_ck_pg_at" "$CLK_POLL_FINE" "$CLK_MAX_PG" 0 \
        || { _clk_abort "PAINTGO 读取失败（$_MBX_ERR）"; break; }
    _ck_cseq=$_MBX_SEQ

# 出帧：OUT 空则保留上一帧并打 E3 降级；有输出则清屏、首次出帧
#   打 E1~E4、表前给一行异常计数提示，然后写出表头 + Top 行。
    if [ -z "$OUT" ]; then
        printf '\rPROCMON 本轮无输出，保留上一帧（awk rc 见上方）                    \r'
        _warm E3 帧输出 降级 '本轮 awk 无输出'
        _warm_why 受限 本帧 '保留上一帧，不 blank 屏；下一帧继续按外源时钟刷新'
    else
        printf '\033[H\033[J'
        _E_READY=1
        if [ "${_WARM_SHOWN:-0}" -eq 0 ] && \
           { [ -n "${_WARM_SNAP:-}" ] || [ -s "$_l1f" ]; }; then
            printf '  [!] 启动阶段异常：远端 %s 项 + 本机 %s 项（含致命度与影响对象），逐条见本帧输出下方\n' \
                "$_WARM_N_SNAP" "$_L1_N"
        fi
        if [ "${_E_SHOWN:-0}" -eq 0 ]; then
            _warm_grp 'E 首次出帧'
            _warm E1 首帧计算 OK "awk 已调用，P=$_pn Top=$TOPN"
            if [ "$_d_fall" -gt 0 ]; then
                _warm E2 名称来源 降级 "$_d_fall 行回退 [comm]（$_d_hit 行取到完整命令行）"
                _warm_why 受限 'NAME 完整性' '内核线程/zombie 的 cmdline 为空，回退值内核限 15 字符；其余行仍无限显示'
            else
                _warm E2 名称来源 OK '全部行取自 cmdline（ARGS 规则，无限显示）'
            fi
            _warm E3 帧输出 OK '本帧有输出，清屏重画表头 + Top 行'
            _warm E4 输出时刻 OK "外源时钟 PAINTGO 指挥输出（邮箱 1ms 细轮询），目标 ${INTERVAL}s，4 时刻闭环（$CLK_SRC 时源）"
            _E_SHOWN=1
        fi
        printf '%s\n' "$OUT"
    fi
# 表后逐条重放启动阶段异常全文（远端快照 + 层① 跨层文本），首次清屏
#   且未重放过时执行一次；两段各自独立，任一段为空不影响另一段。
    if [ "${_E_READY:-0}" -eq 1 ] && [ "${_WARM_SHOWN:-0}" -eq 0 ]; then
        if [ -n "${_WARM_SNAP:-}" ]; then
            _warm_grp '异常摘要（远端启动阶段，跨首帧清屏保留）'
            printf '%s' "$_WARM_SNAP"
        fi
        if [ -s "$_l1f" ]; then
            _warm_grp '异常摘要（本机启动阶段，层① 传递）'
            while IFS= read -r _l1l || [ -n "$_l1l" ]; do
                printf '%s\n' "$_l1l"
            done < "$_l1f"
        fi
        _WARM_SHOWN=1
    fi
# 轮尾：整帧写出完成后打 t_paint 并回 DONE；随后读 M 的 WARN。
#   M 只写固定告警类别，这里再按「类别变更 + 一会话最多 2 次」双去重，
#   即便类别交替也不会每帧刷 E4 降级 + why。
    _ck_now || { _clk_abort 'DONE 打点失败（时源不可用）'; break; }
    _ck_paint=$_US
    _ck_aseq=$(( _ck_aseq + 1 ))
    _mbx_send "$CLK_ACK" "$_ck_aseq" DONE "$_ck_paint" "$_ck_recv" \
        || { _clk_abort 'DONE 回报失败（邮箱不可写）'; break; }
# 下帧 GO 粗睡目标：lead 在 [MIN,MAX] 自适应，按最早可能时刻提前 GUARD
#   开始 5ms 粗轮询；GO 晚于预估时继续轮询，不会漏、也不会提前放行。
    _ck_go_at=$(( (_ck_Tn + ITV_US - CLK_LEAD_MAX - CLK_MBX_GUARD) % 1000000000 ))
    [ "$_ck_go_at" -lt 0 ] && _ck_go_at=$(( _ck_go_at + 1000000000 ))
        _ck_wline=""
        if [ -s "$CLK_WARN" ]; then
            read -r _ck_wline 2>/dev/null < "$CLK_WARN" || \
                read -r _ck_wline 2>/dev/null < "$CLK_WARN"
        fi
        if [ -n "$_ck_wline" ] && [ "$_ck_wline" != "${_ck_last_warn:-}" ] \
           && [ "${_E4_N:-0}" -lt 2 ]; then
            _warm E4 输出时刻 降级 "$_ck_wline"
            _warm_why 受限 帧相位 '已按一阶预测拉回或保持绝对网格；本帧相位受影响'
            _ck_last_warn=$_ck_wline
            _E4_N=$(( ${_E4_N:-0} + 1 ))
        fi
    FIRST=0
    PREV_UP="$_up_now"
done
# 会话结束：清理基线、终止 M、按 PID 清时钟文件。握手断裂用
#   exit 70 让层① 打「监控已中断」；用户主动信号走 trap 的 exit 0。
_clear
[ "${_clk_broken:-0}" -eq 1 ] && exit "$CLK_ABORT_RC"
# PROCMON_ENGINE_END
REMOTE_EOF
)
# 【构建：参数块 + 镜像块一次拼接】不再有 21 个占位符、不再有 sed
#   表达式与字符串替换双路径。PARAM_BLOCK 把层① 的 21 个常量写成
#   层② 开头的赋值行；MIRROR_SRC 是 9 组函数的唯一来源（层① 已 eval）。
#   块槽标记独占一行，用纯参数展开替换，零循环、零 fork、零转义依赖。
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

# 两个正则只用于「匹配」heredoc 锚点行，不是与锚点行逐字相同。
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

# 常驻引擎完好性：首行 `# PROCMON_ENGINE_VER=N`、末行哨兵、行数 >100。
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
# 引擎落盘：目录不可写则逐级回退，全不可写时 ENGINE_NOFILE=1 直接
#   走 stdin 喂远端；同时写 procmon_remote.sh 与 procmon_engine.awk
#   两个载体，首行版本戳由 printf 生成。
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
            _warm C1 引擎目录 OK "$ENGINE_DIR 可写"
        else
            _warm C1 引擎目录 降级 "脚本目录不可写，改用 $ENGINE_DIR"
            _warm_why 无碍 引擎位置 '只是落盘位置变化；文件方式 / stdin 降级都指向同一可写目录'
        fi
    else
        ENGINE_DIR=$SELF_DIR
        _warm C1 引擎目录 降级 '所有候选目录都不可写'
        _warm_why 受限 引擎位置 '现成引擎若完好仍可复用；需重建时由 C4 走 stdin 直喂'
    fi
    _ee_main="$ENGINE_DIR/procmon_remote.sh"
    _ee_awk="$ENGINE_DIR/procmon_engine.awk"
    _engine_intact "$_ee_main" "$ENGINE_VER"; _ee_ok=$_EI_OK
    if [ "$_ee_ok" -eq 1 ] && [ -f "$_ee_awk" ]; then
        _engine_intact "$_ee_awk" "$ENGINE_VER"; _ee_ok=$_EI_OK
    fi
    if [ "$_ee_ok" -eq 1 ]; then
        _warm C2 引擎完整 OK "版本 $ENGINE_VER 三重校验通过（首行戳/末行哨兵/行数），复用"
    else
        _warm C2 引擎完整 修复 "版本 $ENGINE_VER 不符或半截，重建主脚本 + 预抽 .awk"
        _warm_why 无碍 启动耗时 '重建 = 一次拼接参数块与镜像块；sed 可用时额外预抽 .awk，之后每轮复用'
        build_remote
        ( {
            printf '# PROCMON_ENGINE_VER=%s\n' "$ENGINE_VER"
            printf '%s\n' "$REMOTE"
        } > "$_ee_main" ) 2>/dev/null
        chmod 666 "$_ee_main" 2>/dev/null
        # 【单元幂等】重建后立刻重校验：_EI_OK / _ee_ok 统一反映「本次结束时
        #   引擎是否完好」，不再泄漏检查过程中的瞬时值；重复调用状态收敛。
        _engine_intact "$_ee_main" "$ENGINE_VER"; _ee_ok=$_EI_OK
        if [ ! -s "$_ee_main" ]; then
            ENGINE_NOFILE=1
            printf "${YEL_PRI}PROCMON 提示：所有目录都不可写，引擎改走 stdin 直喂${RST_PRI}\n" >&2
            _warm C2 引擎完整 降级 '主脚本写不进，改 stdin 直喂'
            _warm_why 受限 下发通道 '每次会话重喂 REMOTE，不落盘复用；脚本逻辑逐字一致'
        fi
    fi
    _EI_OK=$_ee_ok
}

_EP_SQ=""
ENGINE_DIR=""             # 引擎实际落盘目录，SELF_DIR 不可写时自动回退
ENGINE_NOFILE=0           # 所有目录都不可写时直接走 stdin 喂远端
# 远端路径含单引号时转义为 '\'' 序列，目标目录不变；_EP_SQ 供 PARAM_BLOCK 取值。
_esc_paths() {
    _ep_quiet=${1:-0}        # 1 = build_remote 内部调用，不重复打状态行
    case "${ENGINE_DIR:-$SELF_DIR}" in
        *"'"*)
            _EP_SQ=$(_strrep "${ENGINE_DIR:-$SELF_DIR}" "'" "'\\''")
            if [ "$_ep_quiet" -eq 0 ]; then
                _warm C3 路径转义 降级 "目录含单引号，已转义（${ENGINE_DIR:-$SELF_DIR}）"
                _warm_why 无碍 路径表示 '单引号在单引号上下文里改为转义序列，目标目录不变'
            fi
            printf "${YEL_PRI}PROCMON 提示：脚本目录含单引号，路径已自动转义${RST_PRI}\n" >&2 ;;
        *)
            _EP_SQ=${ENGINE_DIR:-$SELF_DIR}
            [ "$_ep_quiet" -eq 0 ] && _warm C3 路径转义 OK '无需转义' ;;
    esac
}

# 纯参数展开字符串替换；_esc_paths 转义单引号时使用。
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


# 【层① 异常跨层通道】把本轮 A~C 的非 OK 全文写进引擎目录，层② 首次
#   清屏时与远端快照一起重放。目录不可写时静默跳过（层② 仍只重放远端段）。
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

# 【会话执行·无线路径】写层① 异常文件 → 下发引擎 → adb shell 运行层②
#   → 记录 MON_RC。
#   129/130/131/143 是用户主动中断，直接结束会话；70（握手断裂）与
#   71（时钟前置不满足）显式排除在 C4「1..127 重喂 stdin」之外；
#   其余 1..127 才按文件下发失败重喂 stdin 重试一次。
run_monitor() {
    printf "${GRN_PRI}已连接 %s（%s），启动监控… Ctrl+C 退出程序${RST_PRI}\n" \
        "$SERIAL" "$ANCHOR"
    _warm_grp 'C 引擎下发'
    _ensure_engine
    _esc_paths
    _n20_tick
    _write_l1_anom
    if [ "$ENGINE_NOFILE" -eq 1 ]; then
        _warm C4 下发通道 OK 'stdin 直喂 REMOTE（目录全不可写，不落盘）'
        printf '%s\n' "$REMOTE" | "$ADB" -s "$SERIAL" shell sh -s
    else
        _warm C4 下发通道 OK "文件方式 sh '$_EP_SQ/procmon_remote.sh'"
        "$ADB" -s "$SERIAL" shell "sh '$_EP_SQ/procmon_remote.sh'"
    fi
    _rm_rc=$?
    MON_RC=$_rm_rc
    case "$_rm_rc" in 129|130|131|143) _bye ;; esac
    [ "$_rm_rc" -eq "$CLK_ABORT_RC" ] && { cleanup; return 0; }
    [ "$_rm_rc" -eq "$CLK_NOSRC_RC" ] && { cleanup; return 0; }
    if [ "$_rm_rc" -ne 0 ] && [ "$_rm_rc" -lt 128 ]; then
        _warm C4 下发通道 降级 "首次下发 rc=$_rm_rc，重喂 stdin 重试"
        _warm_why 无碍 下发通道 '同一份脚本改走 sh -s，逻辑逐字一致'
        if [ "$ENGINE_NOFILE" -eq 1 ]; then
            printf '%s\n' "$REMOTE" | "$ADB" -s "$SERIAL" shell sh -s
        else
            printf "${YEL_PRI}文件方式不可用，退回 stdin 管道…${RST_PRI}\n"
            "$ADB" -s "$SERIAL" shell sh -s < "$ENGINE_DIR/procmon_remote.sh"
        fi
        _rm2_rc=$?
        MON_RC=$_rm2_rc
        if [ "$_rm2_rc" -ne 0 ]; then
            printf "${YEL_PRI}PROCMON stdin 降级仍失败（rc=%s），本轮放弃，回主循环重连${RST_PRI}\n" \
                "$_rm2_rc"
            _warm C4 下发通道 失败 "stdin 降级仍失败（rc=$_rm2_rc）"
            _warm_why 致命 本轮监测 '本轮放弃；回主循环 sleep 1 后自动重连'
        fi
    fi
    cleanup
}

# 【会话执行·本机直采】跳过无线 adb，用 su / rish 前缀跑同一份层②；rc 语义与 run_monitor 相同。
run_local_monitor() {
    printf "${GRN_PRI}已通过 %s 取得 shell 身份，跳过无线 ADB，直接本机采集… Ctrl+C 退出程序${RST_PRI}\n" \
        "$PRIV_CMD"
    _warm_grp 'C 引擎下发'
    _ensure_engine
    _esc_paths
    _n20_tick
    _write_l1_anom
    if [ "$ENGINE_NOFILE" -eq 1 ]; then
        _warm C4 下发通道 OK 'stdin 直喂 REMOTE（目录全不可写，不落盘）'
        printf '%s\n' "$REMOTE" | $PRIV_CMD 'sh -s'
    else
        _warm C4 下发通道 OK "文件方式 sh '$_EP_SQ/procmon_remote.sh'"
        $PRIV_CMD "sh '$_EP_SQ/procmon_remote.sh'"
    fi
    _lm_rc=$?
    MON_RC=$_lm_rc
    case "$_lm_rc" in 129|130|131|143) _bye ;; esac
    [ "$_lm_rc" -eq "$CLK_ABORT_RC" ] && { cleanup; return 0; }
    [ "$_lm_rc" -eq "$CLK_NOSRC_RC" ] && { cleanup; return 0; }
    if [ "$_lm_rc" -ne 0 ] && [ "$_lm_rc" -lt 128 ]; then
        _warm C4 下发通道 降级 "首次下发 rc=$_lm_rc，重喂 stdin 重试"
        _warm_why 无碍 下发通道 '同一份脚本改走 sh -s，逻辑逐字一致'
        if [ "$ENGINE_NOFILE" -eq 1 ]; then
            printf '%s\n' "$REMOTE" | $PRIV_CMD 'sh -s'
        else
            $PRIV_CMD 'sh -s' < "$ENGINE_DIR/procmon_remote.sh"
        fi
        _lm2_rc=$?
        MON_RC=$_lm2_rc
        if [ "$_lm2_rc" -ne 0 ]; then
            printf "${YEL_PRI}PROCMON 本机 stdin 降级仍失败（rc=%s），本轮放弃${RST_PRI}\n" \
                "$_lm2_rc"
            _warm C4 下发通道 失败 "本机 stdin 降级仍失败（rc=$_lm2_rc）"
            _warm_why 致命 本轮监测 '本轮放弃；回主循环 sleep 1 后自动重连'
        fi
    fi
    cleanup
}




printf "${GRN_PRI}Proc.sh | 目标 %s | 本机身份 %s${RST_PRI}\n" "$IP" "$LOCAL_ID"

_WARM_ANOM=""          # 启动段累积；每轮由 _WARM_BOOT 重置，经 L1 文件传给层②
_WARM_N=0
_warm_grp 'A 本地启动'
_env_bad=0
for _t in timeout awk sed; do
    if _tool_ok "$_t"; then :; else
        _env_bad=$((_env_bad + 1))
        case "$_t" in
            timeout)
                _warm A1 工具自检 降级 "$_t 不可用（permission denied?）"
                _warm_why 受限 碰撞速度 '裸 connect 靠每 10 端口 3s 熔断；DROP 时可能拖慢，不影响监测' ;;
            awk)
                _warm A1 工具自检 降级 "$_t 不可用（permission denied?）"
                _warm_why 无碍 洗牌随机性 '改顺序分片，端口零遗漏零重复，仅顺序不随机' ;;
            sed)
                _warm A1 工具自检 降级 "$_t 不可用（permission denied?）"
                _warm_why 无碍 引擎构建 'sed 只用于预抽 awk 副本；缺失时层② 从内嵌 AWK_EOF 自建，采集逻辑不变' ;;
            *)
                _warm A1 工具自检 降级 "$_t 不可用（permission denied?）"
                _warm_why 无碍 引擎构建 '未知工具项，已按无碍降级处理；状态行与 why 契约不变' ;;
        esac
    fi
done
# 【A 段】本机启动状态卡：工具自检、ADB 定位与服务、依赖修复、
#   启动结论、本机进程组优先级。adb 不可用时按结论转本机直采或停在菜单。
[ "$_env_bad" -eq 0 ] && _warm A1 工具自检 OK 'timeout / awk / sed 全可用'

_env_start_bad=0
if resolve_adb; then
    _warm A2 'ADB 定位' OK "$ADB"
    if ! _tmo 8 adb start-server >/dev/null 2>&1; then
        _env_start_bad=1
        _warm A3 'ADB 服务' 降级 'start-server 失败或超时'
        _warm_why 受限 连接 'server 未就绪，connect/校验可能异常；脚本每轮仍重试'
    else
        _warm A3 'ADB 服务' OK 'start-server 已就绪'
    fi
    if [ "$ADB_FIXED" -eq 1 ]; then
        _warm A4 依赖修复 修复 "已自动补 LD_LIBRARY_PATH（$MT_LIBS）"
        _warm_why 无碍 'ADB 定位' '原本缺动态库，补库后功能等价'
    else
        _warm A4 依赖修复 OK '无需补库'
    fi
    _env_note="adb 已就绪，走无线调试自连流程"
else
    _warm A2 'ADB 定位' 失败 "所有候选都不可用${ADB_DIAG:+（$ADB_DIAG）}"
    _warm_why 致命 自动连接 '无法走无线调试；su/rish 可用则转本机直采（受限），否则停在菜单等修复'
    _warm A3 'ADB 服务' 跳过 '无可用 adb，未执行'
    _warm_why 无碍 连接 '无 adb 时不启动 server；由 A5 结论决定是否转本机直采'
    _warm A4 依赖修复 跳过 '无可用 adb，未执行'
    _warm_why 无碍 引擎构建 '补库只服务 adb 定位，无 adb 时无需执行'
    printf "${RED_PRI}    adb      所有候选都不可用${RST_PRI}\n"
    printf '%b' "$ADB_PROBE_LOG"
    case "$ADB_DIAG" in
        missing_lib)
            printf "${RED_PRI}    诊断    缺动态库（CANNOT LINK），不是权限、也不是 W^X${RST_PRI}\n"
            printf "${YEL_PRI}    处理    把 adb 依赖的 .so 放进 MT 的 lib 目录：\n${RST_PRI}"
            printf "${YEL_PRI}              /data/user/0/bin.mt.plus/files/term/lib/\n${RST_PRI}"
            printf "${YEL_PRI}              libbrotlicommon.so、libbrotlidec.so、libbrotlienc.so、\n${RST_PRI}"
            printf "${YEL_PRI}              libc++_shared.so 等（把 Termux 包的 lib/ 整个复制过去），\n${RST_PRI}"
            printf "${YEL_PRI}              .so 权限设 666。放好后脚本会自动补 LD_LIBRARY_PATH。\n${RST_PRI}"
            printf "${YEL_PRI}    或      换静态编译版 adb（甲壳虫 ADB 助手提取版），完全不需要 .so；\n${RST_PRI}"
            printf "${YEL_PRI}    或      MT 管理器升到 ≥ 2.18.5，直接用内置 ADB（最省事）。\n${RST_PRI}"
            _env_note="adb 缺动态库，修好 .so 后脚本会自动恢复"
            ;;
        noexec)
            printf "${RED_PRI}    诊断    二进制无执行位 / 落在 noexec 或 W^X 目录${RST_PRI}\n"
            printf "${YEL_PRI}    处理    adb 放到 .../files/term/bin/ 并长按→属性→权限 755；\n${RST_PRI}"
            printf "${YEL_PRI}            或升到 MT ≥ 2.18.5 用内置 ADB；或改用静态版。\n${RST_PRI}"
            _env_note="adb 无执行权限，修好后自动恢复"
            ;;
        *)
            printf "${YEL_PRI}    诊断    PATH 与常见目录都没找到可用的 adb${RST_PRI}\n"
            printf "${YEL_PRI}    处理    MT 升到 ≥ 2.18.5（内置 ADB）；或把 adb 放 term/bin/ 设 755；\n${RST_PRI}"
            printf "${YEL_PRI}            或 export ADB_BIN=/绝对路径/adb 后重新运行。\n${RST_PRI}"
            _env_note="adb 未安装，修好后自动恢复"
            ;;
    esac
    if resolve_priv; then
        printf "${GRN_PRI}    降级     %s 可用，可直接以 shell 身份采集（不必等 adb）${RST_PRI}\n" "$PRIV_CMD"
        _env_note="adb 不可用，已启用本机高权限直采"
    else
        printf "${YEL_PRI}    降级     su / rish 都不可用；启动 Shizuku 后用 rish 运行，或 root 后 su 运行。${RST_PRI}\n"
        printf "${YEL_PRI}    说明     脚本每轮自动重探测，修好后不必重启；菜单在修好前不会消耗配对码。${RST_PRI}\n"
        [ -z "$_env_note" ] && _env_note="adb 与 su/rish 都不可用，菜单会一直等你修好"
    fi
fi
case "$_env_note" in
    'adb 已就绪'*)
        if [ "$_env_start_bad" -eq 1 ]; then
            _warm A5 启动结论 降级 "$_env_note（但 A3 start-server 异常）"
            _warm_why 受限 连接 'server 未就绪；脚本每轮仍重试，不主动退出'
        else
            _warm A5 启动结论 OK "$_env_note"
        fi ;;
    'adb 不可用，已启用'*)  _warm A5 启动结论 降级 "$_env_note"
                            _warm_why 受限 连接路径 '本机 su/rish 直采；CPU/MEM/NAME 口径与无线路径一致' ;;
    *)                      _warm A5 启动结论 失败 "$_env_note"
                            _warm_why 致命 进入监测 '停在菜单等修复；配对码不消耗、不计失败，每轮自动重探测' ;;
esac
printf "${CYA_PRI}----------------${RST_PRI}\n"
cleanup
_nice20_group
if [ "${_n20_bad:-0}" -eq 0 ]; then
    _warm A6 本机优先 OK "本组 ${_n20_tot:-0} 个普通进程 NI=-20（实时 ${_n20_rt:-0} 个跳过）"
else
    _warm A6 本机优先 降级 "${_n20_bad}/${_n20_tot} 个普通进程未到 -20"
    _warm_why 受限 调度优先级 'renice 可能受限；每轮复核立刻拉回，采集/排版/周期不变'
fi
_WARM_BOOT="${_WARM_ANOM:-}"
_WARM_BOOT_N=${_WARM_N:-0}
_BOOT_PURGED=0                 # 每次脚本运行的第一轮 B 段前清一次设备表

# 【永久失败定性】rc=71 是「无时源 / 无细粒度等待 / 邮箱目录不可写」这类
#   确定性环境失败，每轮必然复现，sleep 1 重连只会无限刷预热。
#   连续 2 次即打印修复指引并结束脚本（返回 1 让调用处 exit 0）。
_main_r71() {
    if [ "$1" -eq "$CLK_NOSRC_RC" ]; then
        _F71=$(( ${_F71:-0} + 1 ))
        # 【单元幂等】停止条件达到后计数饱和在 2，重复执行状态不再变化。
        [ "$_F71" -gt 2 ] && _F71=2
        if [ "$_F71" -ge 2 ]; then
            printf 'PROCMON 环境永久不满足：连续 2 次 rc=%s，停止自动重连。\n' "$1" >&2
            printf '  层② 已是 adb shell(uid=2000)；CMD/ACK 是 TMPD 下的普通文件邮箱，不需要 mknod。\n' >&2
            printf '  请检查 D2 的快照目录是否可写普通文件、D1 的 sleep / D9 的 date 是否可用，再看 D11 的 errno。\n' >&2
            cleanup
            return 1
        fi
    else
        _F71=0
    fi
    return 0
}

# 【main 主循环】每轮先把层① 异常累积重置为启动段快照（不累积历轮），
#   再复核优先级与 adb 恢复情况；按 A5 结论走
#   本机直采或无线连接 → 执行会话 → 按 MON_RC 打 F1 → sleep 1 重连。
#   MON_RC=0 为用户主动中断，非 0 为监控已中断（含 70 / 71 / 137 等）。
while :; do
    _WARM_ANOM="${_WARM_BOOT:-}"
    _WARM_N=${_WARM_BOOT_N:-0}
    _n20_tick
    if [ -z "$ADB" ]; then
        if resolve_adb; then
            printf "${GRN_PRI}检测到 adb 已恢复：%s，自动重连…${RST_PRI}\n" "$ADB"
            if [ "$ADB_FIXED" -eq 1 ]; then
                printf "${GRN_PRI}（已自动补依赖库路径 %s）${RST_PRI}\n" "$MT_LIBS"
            fi
        fi
        [ -n "$PRIV_CMD" ] || resolve_priv
    fi

    if [ -z "$ADB" ] && [ -n "$PRIV_CMD" ]; then
        _warm_grp 'B 连接'
        _warm B1 自动连接 跳过 'adb 不可用，按 A5 结论走本机直采'
        _warm_why 受限 连接路径 '不经无线调试；采集/NAME/精度口径不变'
        run_local_monitor
        if [ "${MON_RC:-0}" -eq 0 ]; then
            _warm F1 会话结果 OK '会话结束（用户主动中断），本次退出，不再自动重连'
            cleanup
            exit 0
        fi
        _warm F1 会话结果 失败 "监控已中断（rc=$MON_RC）"
        _warm_why 致命 本次会话 '本轮监测终止；rc=71 连续 2 次即停止自动重连，其它异常仍 1s 后重连'
        _main_r71 "$MON_RC" || exit 0
        sleep 1
        continue
    fi

    _warm_grp 'B 连接'
    # 【每次运行前】第一轮进入连接前先清干净残留「未知 device」，再自动
    #   重连 / 碰撞。之后主循环重连不再清，避免断掉本次已连上的目标。
    if [ "${_BOOT_PURGED:-0}" -eq 0 ] && [ -n "$ADB" ]; then
        adb_purge_stale 0
        _BOOT_PURGED=1
    fi
    if try_reconnect 1; then
        _warm B1 自动连接 OK "已连上 ${SERIAL:-未知序列号}"
        FAIL=0
    else
        _warm B1 自动连接 失败 '自动发现未找到可用端口'
        _warm_why 致命 自动连接 '转入菜单，由人工配对或碰撞恢复；脚本不主动退出'
        menu_loop; _main_ml=$?
        [ "$_main_ml" -eq 0 ] || continue
        FAIL=0
    fi
    run_monitor
    if [ "${MON_RC:-0}" -eq 0 ]; then
        _warm F1 会话结果 OK '会话结束（用户主动中断），本次退出，不再自动重连'
        cleanup
        exit 0
    fi
    _warm F1 会话结果 失败 "监控已中断（rc=$MON_RC）"
    _warm_why 致命 本次会话 '本轮监测终止；rc=71 连续 2 次即停止自动重连，其它异常仍 1s 后重连'
    _main_r71 "$MON_RC" || exit 0
    sleep 1
done
