# Proc.sh — Android 进程监视器

> 单文件 Android 进程监视器，在 MT 管理器终端里 `sh Proc.sh` 即可运行。自动定位 adb、发现无线调试端口、把采集引擎下发到设备，以 **0.5 秒一帧**输出 Top 20 进程表（CPU / MEM / SCORE / 完整命令行）。
>
> `ENGINE_VER=82` · 单文件约 3200 行 · `/system/bin/sh` + awk · 无需编译、无需安装应用

## 目录

- [它解决什么问题](#它解决什么问题)
- [快速开始](#快速开始)
- [运行要求与依赖](#运行要求与依赖)
- [连接层：adb、端口与配对](#连接层adb端口与配对)
- [帧是怎样产出的](#帧是怎样产出的)
- [输出说明](#输出说明)
- [状态卡契约](#状态卡契约)
- [配置](#配置)
- [落盘文件与清理](#落盘文件与清理)
- [退出码、失败语义与排障](#退出码失败语义与排障)
- [维护契约与验证清单](#维护契约与验证清单)
- [真机兼容与已知边界](#真机兼容与已知边界)
- [附录](#附录)

---

## 它解决什么问题

在 Android 本机终端上实时看进程资源占用，通常要么装一个 App、要么用 `top` 看不全命令行、要么需要 root。`Proc.sh` 的做法是：

- **单文件三层**：一个 `Proc.sh` 内嵌本机控制端、远端 sh 脚本、awk 采集程序，靠 heredoc 锚点在运行时组装，不需要额外部署程序。
- **两条连接路径**：优先走「无线调试 + adb」；adb 不可用时自动降级到 `su` / `rish`（Shizuku）本机直采，采集与显示口径一致。无线路径不需要 root；本机直采需要 root 或 Shizuku。
- **不常驻服务**：层② 由 `adb -s SERIAL shell sh procmon_remote.sh` 启动，本身就是 uid=2000 的 shell 域进程；`awk`、`tr`、`ps`、外源时钟 M 都由它 fork 并继承该权限。层① 留在 app 域保留终端交互，不需要「连上后重启自己」或另起指挥进程。
- **完整命令行优先**：NAME 取 `/proc/PID/cmdline` 全部参数，主路径不截断；完整命令行 > 刷新周期 > 一切优化。

---

## 快速开始

```sh
sh Proc.sh
```

运行时顺序：环境自检（A）→ 清理 adb server 残留设备（B0）→ 自动发现/碰撞端口 → 构建并下发引擎（C）→ 远端启动探测（D）→ 首帧输出（E）→ 进入监测，直到按 `Ctrl+C` 或收到 HUP / INT / QUIT / TERM。

### 场景一：无线调试（推荐，Android 11+）

1. 打开「设置 → 更多设置 → 开发者选项 → 无线调试」，确认已连 Wi-Fi、开关已开。
2. 菜单选 **`2`**（首次配对）：输入 6 位 WLAN 配对码，以及配对弹窗里的「IP 地址和端口」。
3. 配对成功后脚本会再问一次**连接端口**：请抄「无线调试」主页面顶部那个端口，**它和配对弹窗端口不是同一个**；直接回车可试上次成功端口，或提示端口 `34351`。
4. 也可菜单选 **`1`**：在 `30000–49999` 随机并发碰撞；碰撞过程中直接输入端口并回车会立即优先尝试。
5. 配对成功一次后 `PAIRED=1` 长期有效，菜单不再消耗配对码；下次运行优先复用 `LAST_OK_PORT`。

> 配对端口只用于 `adb pair`，连接端口来自「无线调试」主页面顶部；两者填混会连接失败，脚本会明确提示。

### 场景二：本机直采（无无线 adb）

adb 不可用但 `su` 或 `rish` 能取得 uid 0 / 2000 并能读 `/proc/1/stat` 时，自动以 `su -c` / `rish -c` 跑同一份层②，跳过无线调试。状态卡 A5 标「受限」并说明原因；CPU / MEM / NAME 口径与无线路径完全一致。

### 场景三：adb 环境修复

adb 缺失时脚本不会立刻退出，而是停在菜单每轮自动重探测（配对码不消耗、不计失败），修好后不必重启。A2~A4 会给出对应修复指引：

| 诊断 | 处理 |
| --- | --- |
| `missing_lib`（CANNOT LINK，缺 .so） | 把 `libbrotlicommon.so`、`libbrotlidec.so`、`libbrotlienc.so`、`libc++_shared.so` 等放进 MT 的 `.../files/term/lib/`（权限 666）；脚本自动补 `LD_LIBRARY_PATH`。或换静态编译版 adb，或升 MT ≥ 2.18.5 用内置 ADB |
| `noexec`（无执行位 / W^X） | adb 放 `.../files/term/bin/` 并设权限 755；或升 MT ≥ 2.18.5；或改静态版 |
| `missing`（PATH 与常见目录都没找到） | `export ADB_BIN=/绝对路径/adb` 后重跑；或升 MT ≥ 2.18.5 |

---

## 运行要求与依赖

| 项目 | 说明 |
| --- | --- |
| 系统 | Android，`/system/bin/sh`（mksh R59 实测兼容），`/proc` 可读 |
| 终端 | 推荐 MT 管理器终端；Termux 亦可 |
| 连接 | 二选一：无线调试 + `adb`；或 root / Shizuku + `rish` 本机直采 |
| 必需工具 | `awk`、`tr`、`ps`、`getconf`、`date`、`sleep`（**须支持小数秒**，如 `sleep 0.001`） |
| 可选工具 | `timeout`（带超时执行，缺失则直接执行）、`sed`（预抽 awk 副本，缺失时层② 从内嵌 `AWK_EOF` 自建） |

**不需要** `mknod` / FIFO：M↔W 用两条**普通文件邮箱**通信，只要求目录能写普通文件（D2 用 `: >` 真探针验证）。因为 `/sdcard` 是 FUSE 不实现 `mknod`，部分 ROM 的 SELinux 连 shell 域的 `fifo_file:create` 也拒，邮箱改用普通文件后这些设备同样能跑。

无线路径还需要一个可用的 `adb` 二进制（自动扫描 PATH 与 MT / Termux / `/data/local/tmp` / `/system/bin` 等常见目录，优先存绝对路径）。

---

## 连接层：adb、端口与配对

### 端口发现（4 个来源）

| 来源 | 做法 |
| --- | --- |
| `ports_from_devices` | 读 `adb devices`，`IP:port` 条目优先、其余有效 serial 次之 |
| `ports_from_mdns` | `adb mdns services` 里的 `_adb-tls-connect` / `ipv4:` + `port:` |
| `ports_from_props` | `getprop` 中 key 含 `adb`/`tls` 且带 `port` 的属性，排除 `pair` |
| `ports_from_listen` | `/proc/net/tcp{,6}` 状态 `0A`（LISTEN）的端口，十六进制转十进制 |

`try_reconnect` 顺序：先复用 `adb devices` 里能 `verify_target` 的现有连接 → `LAST_OK_PORT` → `HINT_PORT=34351` → devices 中的 `IP:port` → mDNS → 属性 → 监听端口。连接成功后 `settle_connect` 做最多 3 轮 `shell printf PROCMON_OK` 校验，发现 stale 则 `kill-server + start-server` 自愈。

### 端口碰撞

- 范围 `30000–49999`（20000 个端口），纯 shell/awk 洗牌分片到 N 路，**零遗漏零重复**；seed 按轮次缓存，同一轮重复执行不会洗出不同顺序。
- 默认 `BRUTE_JOBS=8`；未显式设置 `PROCMON_JOBS` 时启用吞吐自适应：按实测「端口/秒」探测并发，增益 >5% 才换档，连续 2 次无提升换方向，收敛后保持 10 轮。
- 每轮开头 `adb_purge_stale 1` 清设备表 + 重置 server；worker 每试 10 个端口检查停止信号 / 3s 时限；命中即停。
- 碰撞期可直接输入端口回车，由独立 reader 写入队列并置停止信号，**不阻塞扫描 worker**；标准输入不可读时只禁用输入框，自动碰撞仍全覆盖（B3 标「受限」）。

### 设备清理（B0）

清理对象：所有 `${IP}:port` 无线条目（含 offline / unauthorized / no permissions / connecting / host / unknown）+ 任意状态非 `device` 的条目；**保留**状态 `device` 且 serial 不是 `IP:port` 的有效设备（emulator-5554 / USB serial）。

动作链：逐条 `adb disconnect` → 无参 `adb disconnect`（全断兜底）→ `kill-server` + `start-server`（清半开 transport）→ 复读 `devices` 校验。仍有残留则 B0 标「降级」并注明「不把它们当可用端口」。调用点固定三处：**启动 B0 / 碰撞入口 / 碰撞每轮**。

> 系统设置「无线调试 → 已配对设备」里显示的「未知设备」是 adbd 侧配对凭据记录，不进 `adb devices`、adb 无删除接口、不参与端口碰撞，**不在清理范围**。脚本与本文档均如实标出，不谎称已清。

### 配对语义

`do_pair` 先试 `adb pair IP:port CODE`，再试 `adb pair IP:port` 并喂 stdin；成功后 `PAIRED=1`、`sleep 1` 自动重连。返回 0 = 配对并连上，1 = 配对失败，2 = 配对已生效但自动发现未找到连接端口（转人工补问端口）。

---

## 帧是怎样产出的

### 三层架构与 heredoc 契约

| 层 | 运行位置 | 职责 |
| --- | --- | --- |
| ① 本机控制进程 | MT 终端 app 域 | adb / su 定位、无线连接与配对、端口碰撞、引擎构建下发、会话主循环、A~C / F 状态卡 |
| ② 远端 sh | `adb shell sh procmon_remote.sh`（uid=2000）或 `su -c` / `rish -c`（shell 域，uid 0/2000） | 环境探测、D/E 状态卡、握手进程 W、每帧采集排版、清屏与异常摘要重放 |
| ③ awk 程序 | 层② fork | 读 `/proc` 与 `/proc/PID/{stat,status,cmdline}`，算 CPU/MEM/SCORE，解析 USER/NAME，输出表头与 Top 行 |

层② 写在 `<<'REMOTE_EOF'` 内，层③ 嵌在层② 的 `<<'AWK_EOF'` 内；两个锚点行与 `# PROCMON_ENGINE_END` 哨兵是构建与完好性校验依据，**改名、移动或删除会破坏常驻引擎复用**。`build_remote` 把 21 个常量拼成 `PARAM_BLOCK`、把 9 组镜像函数 `MIRROR_SRC` 一次插入块槽 `# PROCMON_BLOCK_SLOT`，无占位符、无字符串替换双路径；层① 用 `eval "$MIRROR_SRC"` 定义同一份函数。

### 帧周期唯一实现

每 0.5s 一帧，**只由独立时钟进程 M 的绝对网格 `T0+n×500000us` 指挥输出时刻**。W 不自己 sleep 累加周期、不算下一帧时刻、不追欠账、不自行重锚；旧的自补偿式周期机制已整块删除，连前置条件不满足时的降级托底都不保留 —— 起不来就 rc=71 终止会话、零出表。

M↔W 不靠阻塞 read，而是「粗睡 + 序列号邮箱 + 兜底轮询」：GO 的接收延迟被采集提前量吸收、不进相位；PAINTGO 由 W 按 `Tn−r̂+3ms` 定时唤醒后首次 read 直取（纯忙等实测会饿死 M 的 `date` fork，已关闭），1ms sleep 轮询只兜底 M 偶发写晚的帧；常数偏置由 `r̂` 一阶预测闭环补偿。

### 五段邮箱握手

CMD 邮箱只由 M 写，ACK 邮箱只由 W 写；每条消息格式 `seq TOKEN payload...`，`.tmp+mv` 原子替换、文件不删；读方记住已处理 seq，**只有 seq 更大才消费** —— 这是防粘包、防串帧、防「文件里仍是上一条消息」重复放行的唯一手段。

| 消息（方向） | seq | 校验点 |
| --- | --- | --- |
| `GO`（M→W） | `2n-1` | W 收：令牌 + `emit/Tn/r̂` 均为数字 |
| `ACK`（W→M） | `3n-2` | M 收：令牌 + Tn 帧号一致 + `recv/Tn` 数字 |
| `READY`（W→M） | `3n-1` | M 收：令牌 + `ready` 数字 |
| `PAINTGO`（M→W） | `2n` | W 收：仅令牌（载荷为空） |
| `DONE`（W→M） | `3n` | M 收：令牌 + `recv` 帧号一致 + `paint/recv` 数字 |

任一不符或轮询超时（对端猝死）立刻带具体段名终止：M 写 `.died` 留死因，W 走 `_clk_abort` → rc=70，不再把乱序、串帧或旧消息当成放行信号。

### 一帧的时间线

1. M 按 `Tn−lead` 精确抵达（`_ck_precise`：粗睡到目标前 `CLK_GUARD` us，再用 `_ck_now` 最多 40 次咬住），写 `GO`（带 `t_emit`、本帧 `Tn`、当前 `r̂`）。`lead` 按上一帧采集耗时 `proc` 快升慢降，夹在 `250000~400000us`。
2. W 收 GO，打 `t_recv`，回 `ACK`（带 `t_recv`、`Tn`）。M 打 `t_ack`，得 RTT = `t_ack−t_emit`。
3. W 做采集：`glob /proc/[0-9]*/stat` → 层③ awk（或 shell 降级）算出 OUT；双缓冲 `F_A`/`F_B` 逐帧交替做上一帧基线。完成后回 `READY`（`t_ready`），M 得 `proc = t_ready−t_recv`。
4. M 精确等到 `Tn−r̂` 写 `PAINTGO`；W 睡到 `Tn−r̂+3ms` 醒来首次 read 直取，**OUT 在手绝不先写屏**。
5. W 清屏（`\033[H\033[J`）、写表头 + Top 行，打 `t_paint` 回 `DONE`。M 得 `err = t_paint−Tn`、`pg = t_paint−t_pgemit`。
6. `|err|` 超死区 `CLK_DEAD=3000us` 才用 `0.3r̂ + 0.7×pg` 一阶预测更新 `r̂`（夹在 `500~30000us`）；9 字段 STAT 落盘；WARN 只写固定告警类别，W 侧再按「类别变更 + 一会话最多 2 次」双去重。

**REALTIME 改表判定**：M 拿 `/proc/uptime` 单调轴与墙钟轴做「相邻帧增量之差」比较，超 `CLK_JUMP_US=100000us` 才确证改表 → 告警并在帧末以当前时刻重锚网格、跳过该帧 `r̂` 学习。单纯 `|t_emit−GO|` 偏大只说明精确抵达没咬住，不判改表、不重锚，避免真机每帧误报。

### 时源按消费者分开

| 用途 | 时源 | 失败后果 |
| --- | --- | --- |
| D9 **时钟时源**（帧时刻） | `date +%s%6N`（16 位 / 1us）→ `+%s%3N`（13 位 / 1ms）→ `/proc/uptime` 循环微秒轴；按读数长度判合法性 | 三者都无 → D11 失败、rc=71、不进监测循环 |
| D10 **采样时源**（CPU 环比 Δt） | `/proc/uptime` 两帧第一字段之差；读不到或 `dt<0.01 / dt>60` 时用 `dt_fb=0.5s` 常量 | CPU 数值不再反映实测间隔，**帧时刻不受影响** |

二者可能读同一文件，但一个取绝对值坐网格、一个取差值做除数，精度后果与失败后果互不影响。`dt_fb` 是数值除数兜底，**不是帧周期机制**。

时源分辨率实测参考（源码注释）：`date6` 帧间隔 σ≈3.3ms；`date3` σ≈3.2ms、相位误差均值≈1.5ms；`uptime` σ≈7.6ms、相位误差均值≈2.3ms、峰值 10ms。

### 优先级与节流

- 9 组镜像函数里的 `_nice20_group` / `_n20_tick` 把本进程组普通进程设为 NI=-20，跳过实时调度进程；状态签名不变则静默，降级立刻拉回。
- 层② 主循环里 nice 复核**首帧必查，之后每 10 帧（5s）一次**；发现未到 -20 只追加 2 帧连续复核（有界，不退化成每帧全扫 `/proc`）。

---

## 输出说明

表头形如（`PID 7` / `CPU·MEM 6` / `USER 18` / `SCORE` 按表头长 +4 / `NAME` 末列零宽）：

```
PID     USER                CPU     MEM   SCORE (CPU+MEM)/2  NAME  R:3
```

| 列 | 口径 |
| --- | --- |
| PID / USER | USER 每帧读 `/proc/PID/status` 的 `Uid:` 现算；应用 uid `10000..19999` → `u{userId}_a{appId-10000}`（单用户即 `u0_aXXX`）；其余查 `ps -A -o PID,USER` → `ls -ld /proc/<pid>` → 6 个 passwd 路径，结果落 `procmon_uidmap` 跨帧/跨会话复用 |
| CPU | `Δ(utime+stime)/dtk×100`，`dtk = tot_c−tot_p` 且需 `dtk ≥ NCPU` 且 `dtk < tot_c`；否则回退 `Δ/(CLK_TCK×dt)×100/NCPU`。无 100 夹顶，2 位小数 |
| MEM | `RSS(stat 字段24)×PAGESZ/1024 / MemTotal×100`；MemTotal 每帧实读 `/proc/meminfo` 覆盖注入值，2 位小数 |
| SCORE | `(CPU+MEM)/2`，插入排序维护 Top `TOPN=20` |
| NAME | 完整 cmdline 参数；一次 `cat` 拼流 + 一次 toybox `tr` 把逐 PID 的 20 次 fork 降为 3 个，控制字符归一为可打印字符后再还原。主路径不截断，`NAME_MAX=3072` 仅降级托底 |

**着色规则**

- **红**：`CPU≥90` 或 `MEM≥70` → 整行 6 字段全红。
- **黄**：未标红，且非首帧、该 PID 上帧出现过，并跨过 `CPU>50` 或 `MEM>30` 门限时，某列环比变化率严格 `>70%` → **只该列**标黄（CPU / MEM / SCORE 各自独立判断）。
- R 状态进程 NAME 前加 `>` 反显；表头末列 `R:n` 为本帧 R 状态进程数。

**采集与降级**

- `COLLECT=awk`：`awk getline` 快路径，主循环 glob + getline，C 级 open 零 fork；不可用时降级为 `_shell_collect` 逐文件读 stat 按 TAB 拼行，CPU/MEM/NAME 口径完全一致，耗时由 GO 提前量吸收（D5 标「受限」）。
- awk 输出首行为 `@D 命中数 回退数`，层② 剥离后转 E2：回退行数 >0 时说明有内核线程 / zombie 的 cmdline 为空，NAME 回退 `[comm]`（内核限 15 字符），其余行仍无限显示。
- awk rc 非 0 会即时打到 stderr（0=正常 / 127=命令缺失 / 2=语法错 / 141=SIGPIPE）；OUT 为空则保留上一帧、不清屏、不 blank 屏，并打 E3 降级。

**清屏与摘要重放**

首帧清屏擦掉 A~D 段。层② 在轮首取远端非 OK 快照 `_WARM_SNAP`；层① 在每次会话下发前把 A~C 非 OK 全文写进 `$ENGINE_DIR/procmon_l1_anom.txt`（无线与本机直采都写）。首次真正清屏那一帧，表前给一行异常计数提示，表后按「远端启动阶段」+「本机启动阶段」两段逐条重放；两段各自独立，任一段为空不影响另一段。

引擎目录不可写时层① 静默跳过，层② 仍只重放远端段；层② 的 TMPD 若回退到别的目录，`_l1f` 仍指向首选目录 `TMPD_PREF`，读不到就跳过，不影响出帧。**首帧 awk 无输出不清屏，第 2 帧补上，诊断不丢**。E 组状态卡在清屏后打印；运行时失败行即时上屏、不进启动阶段摘要。

---

## 状态卡契约

进入正常监测前按执行顺序输出 **A~F 六段共 32 个编号**。非 OK 行的**下一非空行**必须紧邻 `└ 【致命度｜对影响对象：后果】`（不隔 `case` / `fi`）。

| 致命度 | 含义 |
| --- | --- |
| 致命 | 当前路径终止 |
| 受限 | 能继续，但有能力 / 精度 / 完整性损失 |
| 无碍 | 功能等价，仅位置或方式差异 |

| 段 | 编号 | 检查项（按执行顺序） |
| --- | --- | --- |
| A 本机启动 | A1–A6 | 工具自检 / ADB 定位 / ADB 服务 / 依赖修复 / 启动结论 / 本机优先 |
| B 连接 | B0–B3 | 设备清理 / 自动连接 / 人工连接 / 碰撞通道 |
| C 引擎下发 | C1–C4 | 引擎目录 / 引擎完整 / 路径转义 / 下发通道 |
| D 远端启动 | D1–D13 | 细粒度等待 / 快照目录 / 环境参数 / 引擎文件 / 采集通道 / 进程可读 / 远端优先 / 就绪规模 / 时钟时源 / 采样时源 / 外源模块 / 时钟同步 / 帧相位 |
| E 首次出帧 | E1–E4 | 首帧计算 / 名称来源 / 帧输出 / 输出时刻 |
| F 会话终态 | F1 | 会话结果 |

影响对象固定 32 个，逐字对应全部 `_warm_why` 调用，不可自造，完整清单见文末**附录 A**。同一编号一轮会话可出现多次（如 D11 先 OK 后失败），每次按各自状态决定是否带 why。

**幂等性**：同一单元重复执行，副作用等于执行一次。纯计算函数（`_trim` / `is_port` / `_strrep` / `_ck_diff`…）只取决于入参；构建替换（`_insert_block` 标记消费 / `_build_param_block` / `_engine_intact` 每次重置 `_EI_OK`）逐字相同；文件写入一律覆盖写（引擎 / `procmon_env` / `uidmap` / `l1_anom` / `CLK_STAT` 与 CMD/ACK 邮箱都用 `.tmp+mv` 原子替换，邮箱靠单调递增 seq 去重，不追加、不删除）；`cleanup` / `_clk_cleanup` 可重入。

三个易破口在函数内再收口一次，不依赖调用点 guard：`_bp_stage_reader` 只留一个 reader（否则孤儿进程抢 fd3）、`_clk_abort` 只诊断一次（否则 D11+why 累积两份）、`adb_purge_stale` 的 quiet=0 B0 卡只打一次但清理动作照做、`_clear` 信号重入直接返回。

累积型是设计而非缺陷：`_WARM_ANOM` / `_WARM_N` / `_F71` / `_round` / `FAIL` / BRUTE 轮次按语义递增，靠主循环每轮重置 `_WARM_BOOT` 防跨轮累积，靠 `_WARM_SHOWN` / `_E_SHOWN` / `_n20_sig` / WARN 内容比对防每帧重放。时间采样函数（`_ck_now` / `_now_ms`）随时钟前进，明确排除。

---

## 配置

### 环境变量

| 变量 | 默认 | 作用 |
| --- | --- | --- |
| `ADB_BIN` | 空 | 运行前 `export ADB_BIN=/绝对路径/adb`，优先于自动扫描 |
| `PROCMON_JOBS` | `8` | 碰撞并发路数；**显式设置后关闭自适应**（`JOBS_AUTO=0`），固定为该值 |

adb 缺动态库时脚本自动把 MT / Termux 的 lib 目录补进 `LD_LIBRARY_PATH` 并重试（A4 标「修复」）。

### 21 个注入常量（PARAM_BLOCK）

改动会经 `PARAM_BLOCK` 写进落盘层②，故**也需递增 `ENGINE_VER`**。

| 常量 | 值 | 含义 |
| --- | --- | --- |
| `INTERVAL` / `ITV_US` | `0.5` / `500000` | 目标帧间隔 / 网格周期 us |
| `EXT_CPU` / `EXT_MEM` | `90` / `70` | 整行标红阈值 |
| `WARN_CPU` / `WARN_MEM` | `50` / `30` | 环比标黄的门限 |
| `REL_PCT` | `70` | 环比变化率阈值 % |
| `TOPN` / `NAME_MAX` / `USER_W` | `20` / `3072` / `18` | Top 行数 / NAME 降级托底 / USER 列宽 |
| `ENGINE_VER` | `82` | 常驻引擎版本戳 |
| `CLK_L0` / `CLK_DEAD` / `CLK_GUARD` | `5000` / `3000` / `4000` | `r̂` 初值 / 死区 / 粗睡余量 us |
| `CLK_ABORT_RC` / `CLK_NOSRC_RC` | `70` / `71` | 握手中断 / 时钟前置不满足 |
| `CLK_JUMP_US` | `100000` | 墙钟跳变判定阈值 us |
| `CLK_LEAD_MIN` / `CLK_LEAD_MAX` / `CLK_LEAD_MARGIN` | `250000` / `400000` / `80000` | GO 提前量下限 / 上限 / 余量 us |
| `TMPD_PREF` | `ENGINE_DIR`（单引号已转义） | 层② 快照首选目录 |

层① 另有不注入的常量：`HINT_PORT=34351`、`BRUTE_LO=30000` / `BRUTE_HI=49999`、`MAX_FAIL_HINT=3`、`IP=127.0.0.1`、颜色序列。

### 层② 局部时钟常量（不进 PARAM_BLOCK）

| 常量 | 值 | 用途 |
| --- | --- | --- |
| `CLK_POLL_GO` / `CLK_POLL_FINE` | `0.005` / `0.001` | W 等 GO 粗轮询 / PAINTGO·ACK·READY·DONE 细轮询 |
| `CLK_MAX_GO` / `CLK_MAX_FINE` / `CLK_MAX_PG` | `300` / `1200` / `700` | 1.5s / 1.2s / 0.7s 轮询超时 |
| `CLK_MBX_GUARD` / `CLK_PG_LATE` | `20000` / `3000` | 粗睡提前量 / W 等 PAINTGO 的唤醒偏置 us |

忙等参数保留但全部传 0（实测 600 次忙等会饿死 M 的 `date` fork，把 σ 从 6.5ms 推到 7.6~22.8ms）。

### 9 组镜像函数（MIRROR_SRC）

`_n20_run` / `_n20_members` / `_n20_apply` / `_n20_scan` / `_nice20_group` / `_n20_tick` / `_warm` / `_warm_why` / `_warm_grp`。层① `eval` 定义、层② 构建期插入唯一来源，结构上不可能两份不一致。

---

## 落盘文件与清理

三条回退链各自独立：

| 用途 | 首选 | 回退顺序 |
| --- | --- | --- |
| `ENGINE_DIR`（层① 引擎落盘） | `$SELF_DIR` | `/data/local/tmp` → `/sdcard/Download` → `$PWD` → `/tmp` |
| `TMPD`（层② 快照 / 邮箱） | `TMPD_PREF`（= ENGINE_DIR） | `/data/local/tmp` → `/sdcard/Download` → 当前目录 `.` |
| 碰撞临时目录 | `$SELF_DIR` | `/data/local/tmp` |

全不可写时 `ENGINE_NOFILE=1`，直接 stdin 喂远端、不落盘。

| 文件 | 用途 |
| --- | --- |
| `procmon_remote.sh` | 层② 常驻引擎，首行 `# PROCMON_ENGINE_VER=82` |
| `procmon_engine.awk` | 层③ 副本，末行 `# PROCMON_ENGINE_END` |
| `procmon_l1_anom.txt` | 层① A~C 非 OK 全文，供首帧清屏后重放 |
| `procmon_env` | `CLK / NCPU / MemTotal / PAGESZ` 缓存；命中且字段合法则复用，坏值重建 |
| `procmon_uidmap` | uid→名字缓存，只在缺项时重查 ps / ls / passwd |
| `procmon_$$.a.tmp` / `.b.tmp` | 逐帧交替的双缓冲基线（pid→ticks 等 7 字段） |
| `procmon_nul_sep` | 3 字节 `NUL+DEL+NUL` 拼流哨兵；建不出则 TSEP 为空、awk 自动回退 |
| `procmon_clk_$$.{cmd,ack,stat,warn,died}` | CMD / ACK 邮箱、9 字段 STAT、告警类别、M 死因 |
| `procmon_hit.tmp` / `procmon_in.tmp` / `procmon_stop.tmp` / `procmon_b*.tmp` / `procmon_c*.tmp` | 碰撞命中、用户输入队列、停止信号、分片与计数 |

**引擎复用**：`_engine_intact` 三重校验 —— 首行 `# PROCMON_ENGINE_VER=N`、末行 `# PROCMON_ENGINE_END`、行数 >100；主脚本与 `.awk` 都完好才复用，否则重建（sed 可用时额外预抽 `.awk`）。

**清理语义**：`cleanup` 回收后台作业与临时状态（last/curr_proc_stats.txt、`procmon_*.tmp`、`.procmon_probe*`），**不动常驻引擎**；`_clk_cleanup` 按 PID 清本会话、已在 `/proc` 消失或状态 Z 的历史 `procmon_clk_*`，活着的其它实例文件保留，避免重连窗口误删对方邮箱。Signal trap（`INT TERM HUP QUIT`）独家负责清理，层② **不挂 EXIT trap** —— 命令替换子 shell 执行 trap 0 会删掉基线，导致 CPU 环比与黄色环比永久失效。

---

## 退出码、失败语义与排障

| rc | 含义 | 后续动作 |
| --- | --- | --- |
| `0` / `129` / `130` / `131` / `143` | 用户主动中断（信号走 `_bye` 直接退出） | 打 F1 OK，结束并退出，不再重连 |
| `70` `CLK_ABORT_RC` | 握手断裂 / 邮箱轮询超时 | W 侧 `_clk_abort` 诊断（含 M 死因或「未留死因：SIGKILL / 系统回收 / .died 不可写」）→ F1「监控已中断」→ 1s 后重连 |
| `71` `CLK_NOSRC_RC` | 时钟前置条件不满足：无时源 / `sleep` 不支持小数秒 / CMD·ACK 邮箱目录不可写普通文件 | D11 失败带探针路径与 errno、不进监测循环、零出表；**连续 2 次**即停止自动重连并打印修复指引 |
| 其它非 0 且 <128 | 下发通道或远端会话瞬时异常 | C4 降级为 stdin 重喂同一份脚本重试一次；仍失败本轮放弃、1s 后重连 |

70 / 71 显式排除在 C4「下发通道失败重喂 stdin」的 1..127 分支之外；其余瞬时异常仍 `sleep 1` 重连。

### 常见问题排查

| 现象 | 先看哪里 | 处理 |
| --- | --- | --- |
| 一直停在菜单、adb 不可用 | A2 的 `ADB_DIAG` 与 `ADB_PROBE_LOG` | 按 [场景三](#场景三adb-环境修复) 补 .so / 755 / `ADB_BIN`；修好后每轮自动重探测 |
| `offline` / `unauthorized` | `fail_hint` 的 `adb devices` 输出 | unauthorized → 选 2 重新配对；offline → 关再开无线调试（连接端口会变），抄新端口 |
| 配对成功但连不上 | 是否把配对弹窗端口填成连接端口 | 连接端口取「无线调试」主页面顶部，二者不同；脚本会拒绝相同值 |
| 连续 rc=71、不刷表 | D1 `sleep`、D2 快照目录、D9 `date`、D11 errno | 层② 已是 shell(2000)，CMD/ACK 是普通文件，**不需要 mknod**；检查目录能否写普通文件 + `.tmp` + `mv` |
| rc=70 反复重连 | D11 失败卡里的「M 侧原因」 | 看 `procmon_clk_$$.died` 是否留下 GO/ACK/READY/PAINTGO/DONE 具体段名 |
| 屏幕一直不刷新 / 保留上一帧 | E3 降级 + stderr 的 awk rc | 0=正常 / 127=命令缺失 / 2=语法错 / 141=SIGPIPE；下一帧继续按外源时钟刷新 |
| NAME 变短、带 `[comm]` | E2 回退行数 | 内核线程 / zombie 的 cmdline 为空，回退值内核限 15 字符；其余行仍无限显示 |
| CPU 数值不再反映实测间隔 | D10「/proc/uptime 不可读」 | Δt 恒用 `dt_fb=0.5s`；帧时刻不受影响 |

排障顺序建议：D1 → D2 → D9 → D11 → `CLK_STAT` 9 字段（`t_emit / t_recv / t_ack / t_paint / Tn / err / RTT / proc / r̂`）。

---

## 维护契约与验证清单

改代码前请逐条对照：

- 改层② / 层③ **行为或 heredoc 内的注释文字**，必须递增 `ENGINE_VER`，否则常驻引擎按版本戳继续复用旧副本（注释也会写进落盘引擎）。
- 改层② 的 `_warm*` 镜像必须两份同步；新增常量必须同时补 `_build_param_block` 的赋值行与层② 的变量引用；不得引入占位符或字符串替换双路径。
- 增删 `_warm_why` 影响对象必须同步头部 32 个声明及配套规格清单；新增会打印状态卡或写共享状态的函数，必须自带重复调用 guard 或累积重置点。
- 设备清理只在层① 连接层，新增/改动调用点必须同时覆盖「启动 B0 / 碰撞入口 / 碰撞每轮」三处。
- 若存在配套自监视脚本，其 `[READ] 文案` 需随显示口径同步。

**建议验证清单**

1. `sh -n Proc.sh` 语法检查；首行版本戳与 `ENGINE_VER` 一致。
2. 两个锚点行 `REMOTE_EOF` / `AWK_EOF` 与末行 `# PROCMON_ENGINE_END` 位置未变。
3. 连续两轮运行：状态卡不重复累积、引擎被复用（C2 OK）、`_WARM_BOOT` 每轮重置。
4. 断网 / 杀 adb server / 改表时间，验证自动重连与「时源跳变，网格已重锚」告警。
5. 制造 D11 前置失败（改坏 `sleep` 探测或 TMPD 权限），确认 rc=71、零出表、连续 2 次后停止重连。
6. 制造握手失败（删 CMD 邮箱），确认 rc=70、D11 带具体段名、1s 后重连。
7. `CLK_STAT` 9 字段随时间收敛；`WARN` 不每帧刷屏。
8. 首帧 awk 无输出时第 2 帧补清屏，A~C 与远端异常摘要两段都重放。

脚本头部注释引用的《当前规格说明.md》为配套规格文档（第 2 节状态卡契约、第 5 节时钟、第 8 节真机兼容、第 10 节维护契约、第 11 节验证、第 15 节源码编译实证、附录 A~E 清单）。**若仓库中没有该文档，以 `Proc.sh` 头部注释为准**。

---

## 真机兼容与已知边界

**源码编译实证**（mksh R59 / one-true-awk / toybox 0.8.15）：

- mksh `$(( ))` 为 32 位有符号，`$((0x7fffffff+1)) = -2147483648`；计时用字符串裁剪的小范围循环微秒轴避开大数溢出，前导零用 `_ck_ltrim0` 去掉避免 08 被当非法八进制。
- one-true-awk 的 `sprintf("%c",0)` 返回空串（POSIX 未定义）；NUL 检测靠 `length(NUL)==1` 校验 + 逐字符扫描兜底，`\001` / `\033` 走 POSIX `\ddd` 字面量。
- toybox `tr` 不展开 `\ooo-\ooo` 转义区间；SET1 逐字节列写 32 项、SET2 等长。
- 颜色序列用 `length(esc)==1` 判断，不满足则全部置空。

**已知边界**

- 帧周期**无降级托底**：时源 / 细粒度等待 / 邮箱目录任一不满足即 rc=71 终止会话、零出表，不以任何其它周期机制顶替。
- 系统设置里的「未知设备」配对凭据无法通过 adb 删除，脚本不谎称已清。
- NAME 控制字符经 `tr` 归一为可打印字符，**并非逐字节原样**。
- 需要 `sleep` 支持小数秒；`timeout` / `sed` 缺失时走退化路径而非报错退出。
- `awk getline` 不可用时采集耗时上升，由 GO 提前量吸收，帧周期仍由 M 的绝对网格决定。

---

## 附录

### 附录 A：影响对象清单（32 个，固定）

`连接` · `自动连接` · `进入监测` · `连接路径` · `碰撞速度` · `碰撞期手工输入` · `洗牌随机性` · `引擎构建` · `引擎位置` · `引擎来源` · `下发通道` · `路径表示` · `启动耗时` · `快照位置` · `采集速度` · `采集数据` · `调度优先级` · `NAME 完整性` · `ADB 定位` · `本帧` · `本轮碰撞` · `本轮监测` · `本次输入` · `本次选择` · `本次会话` · `本次配对` · `本次连接` · `碰撞路径` · `时钟时源` · `采样时源` · `外源模块` · `帧相位`

### 附录 B：状态卡编号索引

`A1` 工具自检 · `A2` ADB 定位 · `A3` ADB 服务 · `A4` 依赖修复 · `A5` 启动结论 · `A6` 本机优先
`B0` 设备清理 · `B1` 自动连接 · `B2` 人工连接 · `B3` 碰撞通道
`C1` 引擎目录 · `C2` 引擎完整 · `C3` 路径转义 · `C4` 下发通道
`D1` 细粒度等待 · `D2` 快照目录 · `D3` 环境参数 · `D4` 引擎文件 · `D5` 采集通道 · `D6` 进程可读 · `D7` 远端优先 · `D8` 就绪规模 · `D9` 时钟时源 · `D10` 采样时源 · `D11` 外源模块 · `D12` 时钟同步 · `D13` 帧相位
`E1` 首帧计算 · `E2` 名称来源 · `E3` 帧输出 · `E4` 输出时刻
`F1` 会话结果

### 附录 C：术语表

| 术语 | 含义 |
| --- | --- |
| M / W | 外源时钟进程（层② fork）/ 层② 握手主进程 |
| CMD / ACK | 两条普通文件邮箱；M 只写 CMD，W 只写 ACK |
| GO / PAINTGO | M 发的「开始采集」/「允许写屏」放行令 |
| `r̂` | 放行→写屏常数偏置的一阶预测值，闭环补偿相位 |
| `lead` | GO 提前量，按采集耗时自适应，夹在 250~400ms |
| `dt_fb` | CPU 环比 Δt 的数值兜底常量，不是帧周期机制 |
| `F_A` / `F_B` | 逐帧交替的双缓冲基线文件 |
| STAT | M 每帧落盘的 9 字段时序明细 |
| TMPD / ENGINE_DIR | 层② 快照目录 / 层① 引擎落盘目录（回退链不同） |

---

*本 README 依据 `Proc.sh`（ENGINE_VER=82）源码整理；行为以源码与头部注释为准。*
