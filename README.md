# znkeeper

KernelSU 模块：Zygisk Next 守护进程看门狗 + **Vector 框架一键修复/恢复**。

适用于**临时 root**（exploit post-boot，真重启即失）的设备——本仓库的部署环境为 Redmi "dash"（HyperOS 4.0.3 / Android 17，内核 6.6.118-ogki，锁 BL），root 来源为 LSPromise 漏洞链，框架为 [JingMatrix/Vector](https://github.com/JingMatrix/Vector)（替代在该 ROM 上确定性崩溃的 LSPosed 2.2.1），Zygisk 实现为 Zygisk Next 1.5.2。

## 组成

```
├── module.prop            # KSU 模块元数据（id=znkeeper）
├── action.sh              # 管理器 Action 按钮 / 终端入口：三态诊断 + 音量键菜单修复
├── service.d/znkeeper.sh  # 看门狗：每次 ksud service 阶段(软重启/开机)自动拉起 ZN 守护进程
├── install.sh             # 主机侧一键装机（adb + su）
└── README.md
```

设备上的部署位置：

| 文件 | 设备路径 | 权限/上下文 |
|---|---|---|
| `action.sh` | `/data/adb/modules/znkeeper/action.sh` | 0744 `magisk_file` |
| `module.prop` | `/data/adb/modules/znkeeper/module.prop` | 0644 `magisk_file` |
| `service.d/znkeeper.sh` | `/data/adb/service.d/znkeeper.sh` | 0744 `magisk_file` |

## Action 按钮行为（三态自适应）

1. **健康** → 只打印状态（ZN 注入状态 / vector-cli / 已启用模块数），不做任何事。
2. **异常** → 先显示诊断结果，然后进入音量键菜单（30 秒无按键 = 取消，安全默认）：

   | 按键 | 动作 | 适用场景 |
   |---|---|---|
   | **音量+** | 软重启框架：杀 vectord + `ksud soft-reboot`（全编排：模块清理脚本 → stop → post-fs-data → start → service） | 框架"用着用着坏了"：vectord 被 Vector bug #996 杀死 / system_server 竞态漏注入 |
   | **音量-** | 激活恢复：`ksud sepolicy apply`（ZN + Vector）→ 文件上下文修复 → `ksud post-fs-data`（拉起 ZN 守护进程）→ `ksud services`（拉起 vectord）→ `setprop ctl.restart zygote` 注入 | **重打临时 root 之后**从零拉起（真重启后 sepolicy 丢失、守护进程不存在） |

   两条路径都会关闭全部应用约 1 分钟，且都能修复任意一种异常状态（选错也能修好，只是修复风格不同）。菜单里会显示推荐项。

3. 恢复后自动验证：`znctl status` + zygote/system_server 的 `zygisk_vector` 映射计数 + `vector-cli status`；system_server 漏注入时**自动再重启一次 zygote 重试**。

终端等价入口：`su -c sh /data/adb/modules/znkeeper/action.sh`

## 重打临时 root 后的标准流程

1. 工具箱重新打 root（exploit + 内核模块加载）；
2. KernelSU 管理器 → 模块 → ZN Daemon Keeper → **执行(Action)**；
3. 按提示选 **音量-（激活恢复）**；
4. 约 1 分钟后看输出是否 `ALL GREEN`；若 vectord 验证失败（#996 时机性 bug 秒杀），再按一次重跑即可。

## 细节与坑（本设备实测）

- **守护进程自持性**：zygiskd 一旦运行即可跨 adb su 会话存活，且其 init-ptrace 监控会在 zygote 重启时**自动重新注入**（无需人工干预）。
- **KSU 管理器的模块开关** = 模块目录下的 `disable` 文件；`remove` 文件 = 标记待删。**Zygisk Next 的开关别关**（下次软重启会跳过其脚本）。action.sh 每次运行都会自动摘除 zygisksu/zygisk_vector 上的误标 `disable`/`remove`。
- **sepolicy 不跨真重启**：每次重打 root 后必须重新 apply（音量- 路径已内置）。
- **Vector bug #996**：vectord 在框架重启时可能因 Binder 递归（`mk.onTransact` 栈溢出）秒死，时机性，重跑一次即可；上游 [JingMatrix/Vector#996](https://github.com/JingMatrix/Vector/issues/996)。
- 音量键监听用 `getevent -ql`（参考 [yakidango-official/hotreboot](https://github.com/yakidango-official/hotreboot) 的确认交互模式）。
- 相关参考：[LSPosed/ZygiskNext](https://github.com/LSPosed/ZygiskNext)、Vector #973（ZN≥1.5.0 hyos_runtime API）。

## 安装 / 卸载

主机侧一键安装（需 adb 连接 + 设备已有 root）：

```bash
./install.sh
```

卸载（设备上执行）：

```bash
su -c 'rm -rf /data/adb/modules/znkeeper /data/adb/service.d/znkeeper.sh'
```
