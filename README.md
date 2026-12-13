# znkeeper 2.0

临时 root 设备上的 **Zygisk Next + Vector 守护与救援工具**。不重启手机、不丢 root，
把 Xposed 框架从任何坏状态拉回来；并在日常使用中自动兜底。

- 手机品牌/系统无关：只用 Android 通用机制（`/proc`、init 属性、`/data/adb/modules`）
- root 方案适配层：KernelSU 已实测；Magisk / APatch 按文档实现，**未实测**
- 实测环境：OnePlus PKX110 / Android 16 / KernelSU 3.3.1 / Zygisk Next 1.5.3 / Vector v2.2 (3080)

---

## 1. 为什么软重启后"概率"加载不了框架

这不是玄学，也不（主要）是时机问题。在实测设备上抓到的完整链条：

```
22:28:06  ksud soft-reboot                        ← 旧 vectord (pid 14974) 活着
22:28:07  旧 vectord: System Server died! ... re-injecting...
22:28:13  service 阶段重放 service.sh → 新 vectord (pid 14610) 启动
22:28:13  新 vectord: Dex2oat wrapper daemon crashed
             IOException: Address already in use     ← 旧实例还占着 socket
22:28:14  system_server: Got system server binder via serial on attempt 1.
22:28:14  新 vectord: Fatal signal 11 (SIGSEGV) ... stack overflow
             Cause: stack pointer is not in a rw map; likely due to stack overflow
             回溯每 16 帧一个循环: dk.onTransact → BinderProxy.transact → dk.onTransact → ...
```

即 **Vector 上游 issue [#878](https://github.com/JingMatrix/Vector/issues/878)**：
v2.2 的 release 构建里 daemon 的单实例锁被 R8 裁掉了引用、启动后即被 GC，
于是 `ksud soft-reboot` 重放 `service.sh` 时会起**第二个** daemon；两个实例互相把对方
记成 `originService`，把每个 binder 事务互相转发，直到栈溢出、双双死亡，
system_server 拿不到框架。上游在 2026-10-30 的提交 `5690481`（#1049）修复，
**v2.2 稳定版不含该修复，canary ≥ 3116 才有**。

[#996](https://github.com/JingMatrix/Vector/issues/996)（`kk.onTransact` 递归栈溢出）
是同一种死法——`kk`/`dk` 只是不同构建里 `SystemServerService` 的混淆名。

znkeeper 的应对分两层：

1. **预防**：模块自带 `emulated-soft-reboot.sh`，KernelSU 软重启一开始就先停掉旧 daemon，
   重放的 `service.sh` 只会起一个。你照常在管理器里点软重启即可，无感。
2. **兜底**：真坏了也能救。握手只发生在 system_server 被 fork 出来的那一刻，失败后
   没有任何重试入口，所以"救援"的精确含义是**不真重启**——让 system_server 重来一次
   （关闭所有应用约 1 分钟），root 全程不丢。

> 建议：把 Vector 升到 canary ≥ 3116，从源头消除 #878。znkeeper 在新旧版本上都工作。

---

## 2. 安装

需要 adb 和**已 root** 的设备（临时 root 设备先照常重新 root）：

```bash
git clone https://github.com/onlymykazari/znkeeper && cd znkeeper
./install.sh                 # 推送并安装到 /data/adb/modules/znkeeper，然后打印状态
```

Windows 用 Git Bash。`install.sh` 会剥离 CRLF（`core.autocrlf=true` 的检出推到设备上
每行都带 `\r`，1.2 版就是这么坏的）。

模块是纯脚本模块，KernelSU / Magisk / APatch 都认；KernelSU 管理器里的 **Action** 按钮
就是"诊断 + 修复"。

---

## 3. 用法

```bash
su -c sh /data/adb/modules/znkeeper/znkeeper.sh <命令>
# 或在电脑上：./install.sh <命令>
```

| 命令 | 作用 | 会不会关应用 |
|---|---|---|
| `status [-p]` | 健康检查（`-p` 输出 KEY=VALUE） | 否 |
| `doctor` | 全部现场信息，报 bug 用 | 否 |
| `repair` | 修复，最小动作优先；不带 `--yes` 只做不关应用的部分 | 否 |
| `repair --yes` | 同上，必要时重启 system_server | **是**（约 1 分钟） |
| `bringup --yes` | 重新 root 之后用：先补 SELinux 规则再修复 | 是 |
| `softreboot --yes` | 带守卫的软重启：先停旧 daemon，再走 root 方案自己的流程，并验证 | 是 |
| `enable` | 把被关掉的 Zygisk Next / Vector 模块打开 | 否 |
| `journal [N]` | 最近的日志 | 否 |
| `result [RUN]` | 跟随一次后台修复并返回其退出码 | 否 |
| `watch-start` / `watch` | 启动看门狗 / 前台运行看门狗 | 否 |

**修复的三个级别，由轻到重，永远是够了就停：**

1. **daemon**：保证恰好一个 vectord 在跑。什么都不关。
2. **zygote**：重启主 zygote，让 system_server 从带着模块的 zygote 重新 fork。
   守护进程都还活着，自己会接上去。实测从发出重启到框架加载完成 2.4 秒。
3. **stage**：重放 root 方案的启动阶段（KernelSU 的 soft-reboot）。只在手动
   `repair --yes` 里作为最后手段，因为会跑所有模块的脚本、激活待更新的模块。

**永远不会真重启。**

### 三个场景

**A. 软重启后框架没加载**（本文的起因）

```bash
./install.sh repair --yes
```

**B. 手机真重启过，重新 root 之后**：不用做任何事。重新 root 经 `ksud late-load`
跑模块的 `service.sh`，看门狗自己起来；发现 zygote 里没有框架，就自动走一遍
`bringup` 的链路（拉 daemon → 清 RescueParty 计数 → 重启 zygote → 验证）。
实测在 PKX110 上从看门狗发现到 HEALTHY 全程 29 秒。手动等价命令：

```bash
./install.sh bringup --yes      # SELinux 规则 → Zygisk daemon → vectord → 重启 zygote → 验证
```

**C. 日常**：什么都不用做。`service.sh` 起一个看门狗；daemon 死了它在下一个
tick（默认 20 秒）拉起来，不关任何应用；system_server 里没有框架时它**最多自动重启
一次**（见下面的"有界"），修不好就停下来等你手动 `repair --yes`。

### 退出码

`0` 健康/已修复 · `1` 仍未修好 · `2` 拒绝（非 root、模块被禁用或未安装） ·
`3` 需要 `--yes` · `4` system_server 起不稳，已停手 · `5` 已有修复在跑 · `6` 用法错误

---

## 4. 配置

`/data/adb/znkeeper/config`（KEY=VALUE，缺省值如下）：

| 键 | 缺省 | 含义 |
|---|---|---|
| `WATCHDOG` | `1` | `0`：`service.sh` 不启动看门狗 |
| `WATCH_INTERVAL` | `20` | 看门狗巡检间隔（秒） |
| `AUTO_REPAIR` | `1` | `0`：看门狗和钩子只报告不动手 |
| `AUTO_ZYGOTE_RESTART` | `1` | `0`：自动修复绝不关应用 |
| `AUTO_RESTART_MAX` | `1` | 连续失败几次后不再自动重启 system_server |
| `AUTO_MIN_GAP` | `120` | 两次自动重启的最小间隔（秒） |
| `MAX_RESTARTS` | `2` | 一次手动 `repair --yes` 最多重启几次 |
| `ALLOW_REPLAY` | `1` | `0`：永不降级到完整软重启 |
| `RESTART_TIMEOUT` | `180` | 等新 system_server 起来的超时（秒） |
| `BOOT_SETTLE` | `45` | system_server 启动多少秒后才算"没起来" |

---

## 5. 设计

### 怎么判断"框架在不在"

Vector 只在 system_server 被 fork 的那一刻（`postServerSpecialize`）握手一次。
失败时它调用 `SetAllowUnload(true)`，Zygisk 把模块库卸掉。所以：

- **system_server 的内存映射里有 Vector 的 zygisk 库** ⇒ 握手成功过（这台一加上：健康 3 处映射，坏 0 处）
- 映射不存在 ⇒ zygote 没被注入，或握手时 daemon 不在

辅以 daemon 自己的日志：`Successfully injected Vector IPC binder`（daemon 向
system_server 报到过）。1.2 版用的也是映射这个探针。

"正在启动的 system_server 还没轮到它"——启动未满 `BOOT_SETTLE` 秒或
`sys.boot_completed != 1` 时结论一律是 `PENDING`，谁都不动手。

### 有界

- **单实例**：任何时刻都不允许两个 vectord（#878）。软重启前先停旧的；发现多个就全停再起一个。
- **重启次数**：手动 `repair --yes` 最多 `MAX_RESTARTS` 次 zygote 重启 + 1 次 stage 重放；
  自动最多连续 `AUTO_RESTART_MAX` 次，且间隔不小于 `AUTO_MIN_GAP`。
- **RescueParty**：每次 system_server 启动都记在它的计数上，攒够了会真重启甚至更糟——
  对临时 root 设备就是丢 root。所以每次主动重启前先把 `crashrecovery.rescue_boot_count` /
  `sys.rescue_boot_count` 清零（Vector 自己的 `softReboot` 出于同样的理由做同样的事）。
- **不借刀**：3080 的 `service.sh` 会以 `--system-server-max-retry=3` 启动 daemon，
  桥接失败时 daemon 自己重启 zygote，还不清计数。znkeeper 启动 daemon 时把它关掉，
  重启权收归 repair。
- **崩了就停**：重启后 system_server 的 pid 自己又变了，或一直起不来，立刻停手。

### 扛得住 adb 断线

软重启可能把 adb 传输一起带走（实测 transport id 会变）。所以所有可能重启 system_server
的操作都在**独立会话里后台跑**，日志写 `/data/adb/znkeeper/run/<ID>.log`、退出码写
`<ID>.rc`；前台只是跟随日志。电脑侧 `install.sh` 断线后自动重连再 `result` 跟随。

### 模块脚本要按 root 方案的方式来调

实测踩到的坑，都写进了 `backend_spawn_script`：

- 必须用**绝对路径**：Vector 的 `service.sh` 里 `MODDIR="${0%/*}"`，相对路径调用会让
  daemon 拿到相对 classpath，`UnsatisfiedLinkError` 当场死。
- 必须用 **busybox ash standalone**（`ASH_STANDALONE=1`、`PATH` 前置 busybox）：
  否则 `unshare` 解析到 toybox 版，`Unknown option 'propagation'`。

### 重新 root 之后，先回到 init 的挂载命名空间

`ksud late-load`（重新 root 那一刻）把 stage 脚本跑在一个**引导用的挂载命名空间**里：
那里只有 runtime/i18n/tzdata/virt 几个 APEX，没有 ART APEX——而 Vector 的 daemon 和
CLI 都是 `app_process`，它的 `libnativeloader.so` 恰恰在 ART APEX 里。实测后果：
看门狗活着、健康检查正常、但每次拉 daemon 都以
`CANNOT LINK EXECUTABLE "/system/bin/app_process": library "libnativeloader.so" not found`
失败，直到下一次软重启才有完整命名空间。与手机品牌无关，是 late-load 这条路的性质。

所以 znkeeper 入口处比较自己和 init 的 `/proc/<pid>/ns/mnt`，不一致就用 root 方案
自带的 busybox `nsenter -m -t 1` 重新执行自身（保留 pid，锁和 pid 文件都还有效）。
`doctor` 会报告当前命名空间。

### shell 约束

同时跑在 mksh（`/system/bin/sh`）和 root 方案的 busybox ash（stage 脚本、Action 按钮）下，
所以只用 POSIX sh + `/proc` + 两边都有的工具。具体避开了：`ps -o`（busybox 不认大写列名）、
fd 形式的 `flock`（toybox 不支持，改用 `mkdir` 原子锁）、逐个进程起子 shell
（一次 `grep -l` 扫完约 1000 个进程的 cmdline 只要 32ms）。

---

## 6. 已验证 / 未验证

**在一加 PKX110（Android 16 / KernelSU / Zygisk Next 1.5.3 / Vector 3080）上验证过：**

- 根因复现与定位：#878 的双 daemon 互相转发栈溢出（日志、回溯、socket 冲突三处证据）
- **重新 root 后的自动拉起（场景 B，项目的主要目标）**：设备真实地停在"重新 root、
  zygote 无 Zygisk、无 vectord"的坏状态里，看门狗无人值守地走完全链——拉起 daemon
  （2 秒）→ 清 RescueParty 计数 → 重启 zygote → HEALTHY，全程 29 秒，exit 0
- 从引导命名空间调用时入口自动切到 init 命名空间（doctor/journal 有记录，命令正常执行）
- 救援主路径：手动走通一次；之后由 `install.sh repair --yes` 从
  `BROKEN_SYSTEM_SERVER` 状态自动修好（含 adb 断线重连跟随），exit 0
- 看门狗自愈：`kill -9` daemon → 下一个 tick 拉起 → HEALTHY，全程不关应用
- 看门狗的全部决策分支（AUTO_REPAIR=0 不动手、daemon 起不来时按 `AUTO_MIN_GAP`
  退避、hold 期间不动手、修复锁、预算、失败计数按开机周期算、app_process 预检）：
  33 项断言在设备上 mksh + busybox ash 双环境通过
- `status` / `status -p` / `doctor` / `journal` / `action`，mksh 与 busybox ash 双环境
- shellcheck（`-x -s sh`，跟随 source）无告警；设备端双 shell 语法检查通过
- SELinux 规则重复 apply 无害（已存在时 rc=0，策略保持 Enforcing）
- 软重启的 hold 生效期间（实测约 2.5 分钟），看门狗确实不动手

**没有验证过（不要当成能用）：**

- **`bringup` 命令本身**：它比看门狗自动走的链只多一步 `sepolicy_ensure`——重复
  apply 已单独验证无害，但整条命令没跑过。
- **late-load → 看门狗 → nsenter 的完整自然链**：nseter 修复、看门狗自动拉起、
  从引导命名空间自切命名空间都分别实测过；三者串起来要等下一次真重启后自然发生。
- **`softreboot` 命令 + `emulated-soft-reboot.sh` 钩子在真实 `ksud soft-reboot` 里的表现**：
  实测通过。守卫的软重启后直接 HEALTHY（新 system_server 13 秒），恰好一个 daemon、
  bridge 已连接，Vector 日志里没有 #878 的任何特征（socket 冲突、互相转发、栈溢出）；
  看门狗在过渡期因修复锁正确让路。
- **复现 #878 后的救援**：实测通过。删掉 `/data/adb/lspd/lock` 制造"锁已衰减"的前提
  （这正是 #878 的机制：v2.2 的锁对象被 GC 后文件锁就释放了），再跑一遍重放的
  `service.sh` → 两个活 daemon 被看门狗按名认出（"会互杀，#878"），3 秒全停并起一个
  受管的，system_server 全程不动，没有关任何应用。顺带确认了一个 Vector 行为：
  存活 daemon 的锁还没被 GC 时，新 daemon 的单实例检查会**静默退 0**（无输出、无日志），
  所以 #878 只在 daemon 跑了足够久、锁已衰减后才会发生——这与昨天 8 小时旧 daemon
  出事的现场一致。
- Magisk、APatch 分支；Magisk 自带 Zygisk、ReZygisk 等其他 Zygisk 实现
- Vector canary（≥ 3116，#878 已修复）下的行为；LSPosed
- 1.2 版的那台 Redmi（HyperOS 4 / Android 17）
- 从 zip 经管理器安装（目前只支持 `install.sh`）

---

## 7. 相比 1.2

1.2 的两条路径其实都先 `kill $(pidof vectord)`，所以"碰巧"绕开了 #878，但把它归因成
"上游时机性 bug #996，重跑一次即可"。2.0 的区别：

- 根因明确，并有**无感的预防**（软重启钩子），不再依赖你记得先做什么
- 音量键菜单换成自动诊断：1.2 的两个选项其实都能修，不必让你选；按影响从小到大修，
  够了就停，全部有界
- 修复在后台独立会话里跑，adb 断线也不半途而废；管理器的 Action 窗口被关掉也不影响
- 健康判定、进程识别、脚本调用方式都重写：修掉了相对路径、toybox unshare、
  busybox `ps -o`、CRLF 这几个会直接导致失败的问题
- 只认识 KernelSU 的部分收进 `backend.sh` 一处

---

## 8. 已知限制

- 探针依赖 Vector 2.2 的行为（失败时卸载模块库；daemon 的日志标签）。Vector 大改时需要跟进。
- "托管 daemon"靠记住自己启动的 pid：daemon 改名成 `vectord` 后 cmdline 里看不到参数。
- system_server 里**有**框架而 daemon 长时间缺席时，若 system_server 因任何原因重启
  （测试时见过一次 OPPO 自己代码里的 `DeadObjectException` 崩溃，堆栈里没有 Vector 的帧，
  与 daemon 缺席是否有因果关系未能确认），新起来的 system_server 就没有 Xposed。
  所以看门狗对"daemon 没了"是立即处理的，软重启的 hold 窗口也只有一瞬。
- 测试期间设备在 17:10–17:16 发生过一次非人为的真重启，触发点未能确定。已还原的过程：
  17:08:38 起 system_server 主线程 / ActivityManager / i/o 线程同时卡住 20 秒（内核里
  等页面 I/O），17:08:58 Watchdog 落盘 pre_watchdog ANR（Java 栈抓取失败，
  tombstoned 也超时——整机已卡）；17:10:12 netd 重启，init 的 `onrestart restart
  zygote` 连带重启 zygote（OPPO 记为 `zygote reboot by netd`）；系统没能恢复，
  17:16 整机重启（OPPO 归类 `dump` 型异常重启）。指向 znkeeper 的证据为无：
  当时没有任何 znkeeper 进程在运行（前一次操作在约 75 分钟前且已验证恢复健康），
  znkeeper 也没有任何无进程的延时机制；而整机级卡死（tombstoned 超时）不是
  用户态守护工具能造成的状态。pstore 只有 pmsg、没有 kernel ramoops，
  内核层的最终时刻无法取证。该设备的异常重启计数显示这是它历史上第 2 次
  （另一次为 pmic 电源复位，与本工具无关）。

---

## 文件

```
znkeeper.sh              入口与命令分发
lib/common.sh            日志、配置、进程/锁/等待原语、RescueParty 计数
lib/backend.sh           root 方案适配（KernelSU 实测；Magisk / APatch 未实测）
lib/zygisk.sh            Zygisk 提供方（Zygisk Next 优先）
lib/vector.sh            Vector：模块识别、daemon、CLI、探针
lib/health.sh            探测与结论
lib/repair.sh            三级修复、预算、等待
lib/watch.sh             看门狗
action.sh                管理器 Action 按钮
service.sh               services 阶段：起看门狗
boot-completed.sh        boot-completed 阶段：后台做一次有界检查
emulated-soft-reboot.sh  KernelSU 软重启一开始：先停旧 daemon（#878）
uninstall.sh
install.sh               电脑侧：安装与命令转发
```
