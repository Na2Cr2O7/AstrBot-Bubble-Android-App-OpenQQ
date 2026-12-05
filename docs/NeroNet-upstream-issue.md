# NeroNet on PRoot: binding loads, but message push registration fails

> 拟提交给上游（`RinkaSK/NeroNet`）的 issue 草稿。附：本仓库 `docs/NeroNet-接入评估.md`、`scripts/neronet-proot-patch.mjs`。

## 摘要

在 Android 应用的 PRoot 容器里运行 NeroNet 2.1.2 Linux ARM64 包（Ubuntu 24.04 rootfs，QQ 3.2.35-54395 arm64），
按非 root 身份（`proot -i 1000:1000`）启动：

- 包校验、QQ 识别、QQ 启动、`neronet_live_binding.so` 注入（`/proc/<pid>/maps` 可见）都正常；
- 首次接入能到达 `NERONET_WAITING_FOR_LOGIN_SESSION stage=login`；
- **用户扫码登录成功后立刻**：`componentRefused: NERONET_PUSH_REGISTRATION_FAILED`，按建议重启 QQ 三次无效，最终 `NERONET_NATIVE_CLOSED`；
- 之后 QQ 处于持久登录状态再启动（自动登录更快）时，会退化为 `NERONET_WRAPPER_NOT_LOADED stage=module`，再进入同样的重启-放弃。

## 环境

| 项 | 值 |
|---|---|
| 设备 | OnePlus 6，Android 10（aarch64） |
| 容器 | PRoot（ptrace 用户态模拟），非 chroot/namespace |
| rootfs | Ubuntu 24.04（glibc 2.39） |
| NeroNet | 2.1.2 `linux-arm64`（不使用自带 Node） |
| Node | v26.13.1（另装 v24 亦可，日志仅有版本提示） |
| QQ | 官方 Linux QQ 3.2.35-54395 arm64（`/opt/QQ/qq`），`--no-sandbox` |
| 身份 | `proot -i 1000:1000`，会话内 `id -u` = 1000，`/`、`/root`、`/opt/QQ` 的 stat 均为 1000 |
| 显示 | Xvfb :1 + x11vnc + noVNC（扫码登录用） |

未使用 root：该设备 Magisk 的 `su` 的 `CapEff` 为 0，`chroot`/`mount --bind`/`unshare -m` 均不可用，
所以只能在 PRoot 里跑（这也是本 issue 的背景：不少 Android App 由于厂商限制，root 成本非常高，只能改用 PRoot 分发 Linux 环境）。

## ~~我们~~DeepSeek做的两处兼容补丁（JS 层）

PRoot 有两个 `/proc` 特性会让原版无法认领自己启动的 QQ：

1. **`/proc/<pid>` 的 uid 不翻译**：guest 里 `getuid()`=1000，但 `/proc/<pid>` 仍是宿主 uid（0）。
   `own(pid) = statSync('/proc/'+pid).uid === getuid()` 恒为 false。
2. **`/proc/<pid>/maps` 里是宿主路径**（`/data/data/<pkg>/files/usr/var/lib/.../ubuntu/root/.../neronet_live_binding.so`），
   而 `mapsFile()` 用 guest 路径比较，永远不相等 → 组件被判为 `foreign` → `otherBuildLoaded` → 重启循环。

补丁（幂等，并同步 `SHA256SUMS.txt`，因此 `test-neronet.sh` 仍然通过）：

```js
// 1) own()
if (process.env.NERONET_PROOT_COMPAT === "1")
    return true;
return fs4.statSync(`/proc/${pid2}`).uid === process.getuid();

// 2) mapsFile()：新增路径还原
function neronetProotGuestPath(p2) {
    const root = process.env.NERONET_PROOT_ROOTFS;   // 例如 /data/data/<pkg>/files/usr/var/lib/proot-distro/installed-rootfs/ubuntu
    if (!root || !p2) return p2;
    const prefix = root.endsWith("/") ? root : root + "/";
    return p2.startsWith(prefix) ? "/" + p2.slice(prefix.length) : p2;
}
// 比较时：mapped === wanted || neronetProotGuestPath(mapped) === wanted
```

打完补丁后：`bindingPrepared: true`、`state: structurally-validated`、`qqBuild: 3.2.35-54395`、
`waiting: NERONET_WAITING_FOR_LOGIN_SESSION stage=login` —— 说明补丁解决了认领问题。

## 失败序列（`supervisor-metadata.jsonl`，UTC）

```json
{"utc":"...T02:46:08.905Z","bindingPrepared":true,"state":"structurally-validated","events":1}
{"utc":"...T02:46:09.167Z","qqStarted":true,"pid":25061,"qqBuild":"3.2.35-54395"}
{"utc":"...T02:46:17.410Z","waiting":"component:NERONET_WRAPPER_NOT_LOADED","stage":"module"}
{"utc":"...T02:46:27.990Z","waiting":"component:NERONET_WAITING_FOR_LOGIN_SESSION","stage":"login"}
{"utc":"...T02:52:09.250Z","componentRefused":"NERONET_PUSH_REGISTRATION_FAILED","action":"restart-qq"}
{"utc":"...T02:52:21.885Z","waiting":"component:NERONET_WRAPPER_NOT_LOADED","stage":"module"}
{"utc":"...T02:52:29.771Z","componentUnavailable":true}
{"utc":"...T02:53:13.280Z","qqRestartLimitReached":true,"reason":"component-unavailable"}
{"utc":"...T02:53:13.287Z","standby":true,"reason":"NERONET_NATIVE_CLOSED"}
```

`qq-output.log` 里没有任何 neronet/libpreload 相关报错（只有容器里常见的 dbus/udev/GPU 噪声），
所以组件自身没有把原因写到 stderr。

## 已排除的假设

- **unix socket 路径过长**：实测 guest 路径 94 字节可 `bind`、114 字节失败，就是普通 108 上限；
  `NERONET_NATIVE_ENDPOINT_DIR`（`/root/NeroNet-spike/data/run`，28 字节）+ 文件名远未超限。
  建 socket 本身正常。
- **setpriv 降权**：PRoot 下 `setpriv: setresgid failed: Operation not permitted`，所以只能整会话换身份（`-i`），
  已在用。
- **包/架构**：`test-neronet.sh` 全部通过（132 个文件、native 与 manifest 一致、AArch64 正确）。
- **显示**：Xvfb + x11vnc + noVNC 正常，扫码登录成功，QQ 登录后稳定运行（用户确认）。

## 想请教的问题

1. `NERONET_PUSH_REGISTRATION_FAILED` 在原生组件内部对应哪一步？是否依赖 ptrace 不介入的假设
   （例如读取 `/proc/self/maps`、`dlopen` 拦截、或在网络线程上注册回调）？
2. 是否有可调的 attach 相关超时 / 重试参数？PRoot 下每条 syscall 都被拦截，整体慢一个量级，
   我们怀疑是这个原因导致注册超时。
3. 组件是否必须"在 wrapper.node 加载前完成初始化"？持久登录后 QQ 启动即自动登录，
   我们观察到它会退化到 `NERONET_WRAPPER_NOT_LOADED stage=module`——是否有办法让组件更晚/更早介入？
4. 是否愿意接受一个"非标准环境"开关（类似我们补丁的 `NERONET_PROOT_COMPAT`），
   或把路径比较/uid 认领改成对 PRoot 友好的实现？我们可以提交 PR。
5. 如果 PRoot 明确不在支持范围，也请告知，我们就转向其它方案。

## 附带材料

- 补丁脚本：`scripts/neronet-proot-patch.mjs`（幂等，自动更新 `SHA256SUMS.txt`）
- 验证脚本：`scripts/neronet-spike.sh`（身份检查、socket 路径实验、补丁、启动、诊断导出）
- 完整 `supervisor-metadata.jsonl`、`startup-result.json`、`qq-output.log` 可按需提供
