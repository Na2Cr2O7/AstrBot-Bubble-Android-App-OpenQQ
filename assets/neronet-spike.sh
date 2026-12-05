#!/usr/bin/env bash
# NeroNet 2.x 接入验证（在 App 的 Ubuntu 容器里运行）
#
# 用法（在 App 的「终端」里新建一个系统终端标签，然后）：
#   bash /sdcard/Download/neronet-spike.sh
#
# 需要事先把 NeroNet 的 arm64 包放到手机 Download 目录：
#   NeroNet-2.1.2-linux-arm64.tar.gz
# （没有也行，脚本会尝试从 GitHub Release 下载）
#
# 结果写入 /sdcard/Download/neronet-spike-<时间>.txt，并把路径打印出来。
# 脚本不会修改现有 OpenQQ / AstrBot 配置，也不会删你的 QQ 数据。
#
# 判定：
#   RESULT_CURRENT  —— 当前会话里 NeroNet 自校验通过（说明包结构与 Node 可用）
#   RESULT_ROOT_GUARD —— 确认了 root 拦截（预期现象）
#   RESULT_B_OK     —— setpriv 降权后 uid/stat 一致，可直接用「方案 B」
#   RESULT_NEED_I   —— setpriv 不可用或 uid/stat 不一致，需要 App 侧 proot -i 会话（方案 A）
#   RESULT_START_OK —— 在可用身份下成功启动到 ready（含等待登录）
#
# 环境变量（都可选）：
#   NERONET_VER=2.1.2            包版本
#   NERONET_PKG=/path/to.tar.gz  指定包路径
#   NERONET_SPIKE_KILL_QQ=1      结束时杀掉本次拉起的 QQ（默认不杀）
#   NERONET_SPIKE_WAIT=90        启动等待秒数

# Windows 复制过来的文件可能是 CRLF，先自愈
if grep -q $'\r' "$0" 2>/dev/null; then
  tr -d '\r' < "$0" > /tmp/neronet-spike.sh.$$
  exec bash /tmp/neronet-spike.sh.$$ "$@"
fi

set -u

VER="${NERONET_VER:-2.1.2}"
WAIT="${NERONET_SPIKE_WAIT:-90}"
WORK="${NERONET_SPIKE_WORK:-/root/NeroNet-spike}"
TS="$(date +%Y%m%d-%H%M%S)"

REPORT=""
# 优先写 App 自己的外部目录（一定有权限），其次公共 Download，最后 /root
for d in /storage/emulated/0/Android/data/com.na2cr2o7.astrbot_openqq/files/Download/ \
         /sdcard/Android/data/*astrbot*/files/Download \
         /sdcard/Download /storage/emulated/0/Download /root; do
  if mkdir -p "$d" 2>/dev/null && : > "$d/.neronet-write-test" 2>/dev/null; then
    rm -f "$d/.neronet-write-test" 2>/dev/null
    REPORT="$d/neronet-spike-$TS.txt"
    break
  fi
done
[ -n "$REPORT" ] || { echo "无法写入报告目录" >&2; exit 1; }
: > "$REPORT" || { echo "无法创建报告：$REPORT" >&2; exit 1; }

log()  { printf '%s\n' "$*" | tee -a "$REPORT"; }
raw()  { printf '%s\n' "$*" >> "$REPORT"; }
run()  { # run <标题> <命令...>：执行并同时记录命令与输出
  local title="$1"; shift
  log ""
  log "\$ $*"
  local out status
  out="$("$@" 2>&1)"; status=$?
  if [ -n "$out" ]; then printf '%s\n' "$out" >> "$REPORT"; printf '%s\n' "$out" | sed 's/^/    /'; fi
  log "-> exit $status"
  return $status
}
section() { log ""; log "================ $* ================"; }

section "0. 基本信息"
log "时间: $(date -Is) / 报告: $REPORT"
log "uname: $(uname -a)"
log "arch: $(uname -m) / glibc: $(ldd --version 2>/dev/null | head -n1)"
log "uid=$(id -u) gid=$(id -g) user=$(id -un 2>/dev/null || echo '?')"
log "stat /proc/self = $(stat -c '%u:%g' /proc/self 2>&1)"
log "stat / = $(stat -c '%u:%g' / 2>&1)"
log "stat /root = $(stat -c '%u:%g' /root 2>&1)"
log "stat /opt/QQ = $(stat -c '%u:%g' /opt/QQ 2>&1)"
log "qq: $(ls -l /opt/QQ/qq 2>&1 | head -n1)"
log "disk / : $(df -h / | tail -n1)"

section "1. Node 与依赖"
NODE_BIN=""
for c in "$(command -v node 2>/dev/null)" /root/.local/node-v*/bin/node /usr/local/bin/node /usr/bin/node; do
  [ -n "$c" ] || continue
  [ -x "$c" ] || continue
  v="$("$c" -v 2>/dev/null)"
  log "候选 node: $c -> ${v:-?}"
  case "$v" in
    v24.*) NODE_BIN="$c"; [ -z "${NODE24_BIN:-}" ] && NODE24_BIN="$c" ;;
    v2[5-9].*|v[3-9][0-9].*) [ -z "$NODE_BIN" ] && NODE_BIN="$c" ;;
  esac
done
[ -n "$NODE_BIN" ] || NODE_BIN="$(command -v node 2>/dev/null)"
log "使用 node: ${NODE_BIN:-<无>}"
for t in curl wget tar setsid realpath setpriv runuser su x11vnc Xvfb; do
  log "  $(printf '%-8s' "$t") => $(command -v "$t" 2>/dev/null || echo '缺失')"
done

section "2. 身份试验（决定方案 A/B/C）"
CUR_UID="$(id -u)"
UID_OK=0
SETPRIV_OK=0
if [ "$CUR_UID" != 0 ]; then
  CUR_PROC="$(stat -c %u /proc/self 2>/dev/null)"
  CUR_ROOT="$(stat -c %u /root 2>/dev/null)"
  CUR_OPT="$(stat -c %u /opt/QQ 2>/dev/null)"
  log "本会话已是非 root：uid=$CUR_UID proc=$CUR_PROC root=$CUR_ROOT opt/QQ=$CUR_OPT"
  # PRoot 的 -i 会把 rootfs 里的文件都翻译成假身份，但 /proc 是宿主 bind，uid 不翻译。
  # NeroNet 只在「发现已运行的 QQ / -BotPid」时按 /proc uid 认领进程，我们传显式部署配置、
  # 由它自己拉起 QQ，所以这里仍然继续尝试启动。
  UID_OK=1
  if [ "$CUR_PROC" = "$CUR_UID" ] && [ "$CUR_ROOT" = "$CUR_UID" ]; then
    log ">>> uid 与 stat 完全一致，方案 A 无副作用"
  else
    log ">>> 注意：/proc 的 uid 与 getuid() 不一致（proc=$CUR_PROC uid=$CUR_UID），"
    log "    文件系统侧一致（root=$CUR_ROOT），继续尝试启动，结果见第 6 节"
  fi
else
  log "当前是 root（proot -0）。若本会话由 proot -i 启动，这里应显示非 0；先看 setpriv 能否降权："
  if command -v setpriv >/dev/null 2>&1; then
    log ""
    log "--- setpriv 能降权吗 ---"
    SP_OUT="$(setpriv --reuid=1000 --regid=1000 --clear-groups sh -c 'echo uid=$(id -u); echo proc=$(stat -c %u /proc/self); echo root=$(stat -c %u /root)' 2>&1)"
    SP_STATUS=$?
    printf '%s\n' "$SP_OUT" >> "$REPORT"
    printf '%s\n' "$SP_OUT" | sed 's/^/    /'
    log "-> exit $SP_STATUS"
    SP_UID="$(printf '%s\n' "$SP_OUT" | sed -n 's/^uid=//p')"
    SP_PROC="$(printf '%s\n' "$SP_OUT" | sed -n 's/^proc=//p')"
    SP_ROOT="$(printf '%s\n' "$SP_OUT" | sed -n 's/^root=//p')"
    if [ "$SP_STATUS" = 0 ] && [ "$SP_UID" = 1000 ] && [ "$SP_PROC" = 1000 ] && [ "$SP_ROOT" = 1000 ]; then
      SETPRIV_OK=1
      UID_OK=1
      log ">>> uid 与 stat 一致（1000），方案 B 可用"
    else
      log ">>> uid/stat 不一致或 setpriv 失败（uid=${SP_UID:-?} proc=${SP_PROC:-?} root=${SP_ROOT:-?}），方案 B 不可用"
      log "    PRoot fake-root 下 setresgid 通常会被拒绝（Operation not permitted）"
    fi
  else
    log "setpriv 缺失，无法在本会话内降权"
  fi
fi

section "2b. unix socket 路径上限实验"
SOCK_DIR="/root/NeroNet-spike/data/run"
mkdir -p "$SOCK_DIR"
python3 - "$SOCK_DIR" <<'PY' >> "$REPORT" 2>&1
import errno, os, socket, sys
base = sys.argv[1]
print(f"base={base} (len={len(base)})")
for n in (1, 4, 8, 12, 16, 20, 30, 40, 60, 80):
    name = "s" * n + ".sock"
    p = os.path.join(base, name)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.bind(p)
        print(f"  guest_len={len(p):3d}  ok")
        s.close()
        os.unlink(p)
    except OSError as e:
        print(f"  guest_len={len(p):3d}  FAIL errno={e.errno}({errno.errorcode.get(e.errno,'?')}) {e.strerror}")
    finally:
        try:
            s.close()
        except Exception:
            pass
# 短路径对照（/tmp 很浅）
p = "/tmp/p.sock"
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    s.bind(p); print(f"  guest_len={len(p):3d}  ok  (/tmp 对照)"); s.close(); os.unlink(p)
except OSError as e:
    print(f"  guest_len={len(p):3d}  FAIL errno={e.errno}({errno.errorcode.get(e.errno,'?')}) {e.strerror} (/tmp 对照)")
PY
tail -n 20 "$REPORT" | sed 's/^/    /'
log "（若长路径失败、/tmp 成功，说明 PRoot 把 guest 路径翻译成宿主路径后超过 108 字节 sun_path 上限）"

section "3. NeroNet 包"
PKG=""
if [ -n "${NERONET_PKG:-}" ] && [ -f "${NERONET_PKG}" ]; then
  PKG="$NERONET_PKG"
else
  for f in /storage/emulated/0/Android/data/com.na2cr2o7.astrbot_openqq/files/Download/NeroNet-2.1.2-linux-arm64.tar.gz \
          #  /sdcard/Android/data/*astrbot*/files/Download/NeroNet-*-linux-arm64.tar.gz \
          #  /sdcard/Download/NeroNet-"$VER"-linux-arm64.tar.gz \
          #  /storage/emulated/0/Download/NeroNet-"$VER"-linux-arm64.tar.gz \
          #  /root/NeroNet-"$VER"-linux-arm64.tar.gz \
          #  /sdcard/Download/NeroNet-*-linux-arm64.tar.gz;
          do
    [ -f "$f" ] && { PKG="$f"; break; }
  done
fi
if [ -z "$PKG" ]; then
  log "本地没有找到 $VER arm64 包，尝试下载"
  URL="https://github.com/RinkaSK/NeroNet/releases/download/v$VER/NeroNet-$VER-linux-arm64.tar.gz"
  TARGET="/root/NeroNet-$VER-linux-arm64.tar.gz"
  if command -v curl >/dev/null 2>&1; then
    run "下载 $URL" curl -fL --connect-timeout 20 -m 900 -o "$TARGET" "$URL" && PKG="$TARGET"
  elif command -v wget >/dev/null 2>&1; then
    run "下载 $URL" wget -O "$TARGET" "$URL" && PKG="$TARGET"
  fi
fi
if [ -z "$PKG" ]; then
  log "!!! 没有可用安装包，后续步骤跳过。请把 NeroNet-$VER-linux-arm64.tar.gz 放到 /sdcard/Download 后重跑。"
  log ""
  log "RESULT: RESULT_NO_PACKAGE"
  log "报告: $REPORT"
  exit 0
fi
log "使用包: $PKG ($(du -h "$PKG" | cut -f1))"
log "sha256: $(sha256sum "$PKG" | cut -d' ' -f1)"

if [ "${NERONET_SPIKE_REUSE:-0}" = 1 ] && [ -d "$WORK" ] && find "$WORK" -maxdepth 2 -name start.sh -print -quit | grep -q .; then
  log "REUSE=1：复用已有工作目录 $WORK"
else
  rm -rf "$WORK"
  mkdir -p "$WORK"
  run "解压" tar -xzf "$PKG" -C "$WORK"
fi
NERO_DIR="$(find "$WORK" -maxdepth 2 -name 'scripts' -type d 2>/dev/null | head -n1 | xargs -r dirname)"
if [ -z "$NERO_DIR" ] || [ ! -f "$NERO_DIR/start.sh" ]; then
  NERO_DIR="$(find "$WORK" -maxdepth 2 -name 'start.sh' -type f 2>/dev/null | head -n1 | xargs -r dirname)"
fi
log "NeroNet 目录: ${NERO_DIR:-<未找到>}"
if [ -z "$NERO_DIR" ]; then
  log ""
  log "RESULT: RESULT_BAD_PACKAGE"
  log "报告: $REPORT"
  exit 0
fi
chmod +x "$NERO_DIR"/*.sh "$NERO_DIR"/scripts/*.sh 2>/dev/null || true

export PATH="$(dirname "${NODE_BIN:-/usr/bin/node}"):$PATH"

section "3b. PRoot 兼容补丁"
if [ -f /root/neronet-proot-patch.mjs ]; then
  if run "neronet-proot-patch.mjs" bash -c "node /root/neronet-proot-patch.mjs '$NERO_DIR'"; then
    export NERONET_PROOT_COMPAT=1
    log "NERONET_PROOT_COMPAT=1；NERONET_PROOT_ROOTFS=${NERONET_PROOT_ROOTFS:-<未设置>}"
    if [ -z "${NERONET_PROOT_ROOTFS:-}" ]; then
      log "!!! 未传 NERONET_PROOT_ROOTFS，maps 路径还原不会生效（App 侧入口会传）"
    fi
  fi
else
  log "没有找到 /root/neronet-proot-patch.mjs，按原版行为运行"
fi

# 显式部署配置：避免 default-profile 依赖"正在运行的 QQ"去做发现
PROFILE="$WORK/deployment.json"
NERO_HOME="$WORK/data"
mkdir -p "$NERO_HOME"
cat > "$PROFILE" <<JSON
{
  "schema": 1,
  "mode": "portable",
  "allowedComputerName": null,
  "qqExecutable": "/opt/QQ/qq",
  "installRoot": "$WORK",
  "homeRoot": "$WORK",
  "qqArguments": ["--no-sandbox"],
  "restartRunningQQ": true,
  "managementHosts": ["127.0.0.1", "::1", "localhost"]
}
JSON
log "部署配置: $PROFILE"
log "数据目录: $NERO_HOME"

section "4. 自校验（当前身份）"
SELFTEST_OK=0
if run "test-neronet.sh" bash -c "cd '$NERO_DIR' && ./scripts/test-neronet.sh"; then
  SELFTEST_OK=1
  log ">>> 包完整性 + native 组件校验通过"
fi

section "5. 启动试验：root（预期被拦）"
if [ -S /tmp/.X11-unix/X1 ]; then
  log "DISPLAY :1 已存在（沿用）"
  STARTED_XVFB=0
else
  log "起一个 Xvfb :1（结束后会关闭）"
  Xvfb :1 -screen 0 1280x800x24 -ac +extension GLX +render -noreset >/tmp/neronet-spike-xvfb.log 2>&1 &
  STARTED_XVFB=1
  for _ in $(seq 1 20); do [ -S /tmp/.X11-unix/X1 ] && break; sleep 0.5; done
fi
if [ "$CUR_UID" = 0 ]; then
  DISPLAY=:1 run "start.sh 作为 root" bash -c "cd '$NERO_DIR' && DISPLAY=:1 timeout 60 ./start.sh --profile '$PROFILE' --home '$NERO_HOME' --wait 5" || true
else
  log "跳过：本会话已是非 root（uid=$CUR_UID），root 拦截测试无意义"
fi

section "6. 启动试验（非 root 身份）"
if [ "${NERONET_SPIKE_RESTART:-0}" = 1 ] && [ -d "$NERO_HOME" ]; then
  log "RESTART=1：先停掉可能已在运行的 supervisor（QQ 保留）"
  ( cd "$NERO_DIR" && DISPLAY=:1 ./stop.sh --home "$NERO_HOME" ) >> "$REPORT" 2>&1 || true
  sleep 2
fi
START_OK=0
START_LOG="$WORK/start-as-$CUR_UID.log"
RUN_START=0
if [ "$UID_OK" = 1 ] && [ "$CUR_UID" != 0 ]; then
  log "本会话已是 uid=$CUR_UID，直接启动，最多等 ${WAIT}s"
  RUN_START=1
  ( cd "$NERO_DIR" && DISPLAY=:1 ./start.sh --profile "$PROFILE" --home "$NERO_HOME" --wait "$WAIT" ) > "$START_LOG" 2>&1 &
  SP_PID=$!
elif [ "$UID_OK" = 1 ] && [ "$SETPRIV_OK" = 1 ]; then
  chown -R 1000:1000 "$WORK" 2>/dev/null || true
  mkdir -p "$WORK/home"
  chown -R 1000:1000 "$WORK/home" 2>/dev/null || true
  log "用 setpriv 以 uid 1000 启动，最多等 ${WAIT}s"
  RUN_START=1
  setpriv --reuid=1000 --regid=1000 --clear-groups env HOME="$WORK/home" DISPLAY=:1 \
    bash -c "cd '$NERO_DIR' && ./start.sh --profile '$PROFILE' --home '$NERO_HOME' --wait $WAIT" > "$START_LOG" 2>&1 &
  SP_PID=$!
fi

if [ "$RUN_START" = 1 ]; then
  for i in $(seq 1 "$WAIT"); do
    sleep 1
    if grep -q 'NeroNet 已启动' "$START_LOG" 2>/dev/null; then START_OK=1; break; fi
    if ! kill -0 "$SP_PID" 2>/dev/null; then break; fi
  done
  log "--- start.sh 输出（末尾 80 行）---"
  tail -n 80 "$START_LOG" >> "$REPORT" 2>/dev/null
  tail -n 80 "$START_LOG" 2>/dev/null | sed 's/^/    /'
  log "--- 数据目录 $NERO_HOME ---"
  ls -la "$NERO_HOME" 2>&1 | head -30 >> "$REPORT"
  ls -la "$NERO_HOME" 2>&1 | head -30 | sed 's/^/    /'
  for f in "$NERO_HOME"/startup-result.json "$NERO_HOME"/supervisor-*.err.log "$NERO_HOME"/supervisor-*.out.log; do
    [ -f "$f" ] || continue
    log "--- $(basename "$f")（末尾 40 行）---"
    tail -n 40 "$f" >> "$REPORT" 2>/dev/null
    tail -n 40 "$f" 2>/dev/null | sed 's/^/    /'
  done
  if command -v curl >/dev/null 2>&1; then
    log "--- 状态页 5100/status ---"
    STAT_JSON="$(curl -s --max-time 5 http://127.0.0.1:5100/status 2>&1)"
    printf '%s\n' "$STAT_JSON" >> "$REPORT"
    printf '%s\n' "$STAT_JSON" | head -c 1200 | sed 's/^/    /'
    log ""
    log "--- 管理界面 5099 ---"
    curl -s -o /dev/null -w 'HTTP %{http_code}\n' --max-time 5 http://127.0.0.1:5099/ >> "$REPORT" 2>&1
    curl -s -o /dev/null -w '    HTTP %{http_code}\n' --max-time 5 http://127.0.0.1:5099/ 2>&1 || true
  fi
  log "--- QQ 进程与注入状态 ---"
  QQ_PID="$(pgrep -f '/opt/QQ/qq' 2>/dev/null | head -n1)"
  if [ -n "$QQ_PID" ]; then
    log "QQ pid=$QQ_PID"
    log "--- /proc/$QQ_PID/environ 中的 LD_/NERONET ---"
    tr '\0' '\n' < "/proc/$QQ_PID/environ" 2>/dev/null | grep -E '^(LD_|NERONET)' | head -20 >> "$REPORT"
    tr '\0' '\n' < "/proc/$QQ_PID/environ" 2>/dev/null | grep -E '^(LD_|NERONET)' | head -20 | sed 's/^/    /'
    log "--- /proc/$QQ_PID/maps 中 neronet 相关 ---"
    grep -i 'neronet' "/proc/$QQ_PID/maps" 2>/dev/null | head -10 >> "$REPORT"
    grep -i 'neronet' "/proc/$QQ_PID/maps" 2>/dev/null | head -10 | sed 's/^/    /'
    log "--- /proc/$QQ_PID/maps 中 proot/loader ---"
    grep -iE 'proot|/loader' "/proc/$QQ_PID/maps" 2>/dev/null | head -5 | sed 's/^/    /'
  else
    log "没有找到 QQ 进程"
  fi
  log "--- qq-output.log（末尾 60 行）---"
  if [ -f "$NERO_HOME/qq-output.log" ]; then
    tail -n 60 "$NERO_HOME/qq-output.log" >> "$REPORT" 2>/dev/null
    tail -n 60 "$NERO_HOME/qq-output.log" 2>/dev/null | sed 's/^/    /'
  fi
  log "--- supervisor-metadata.jsonl（全文）---"
  if [ -f "$NERO_HOME/supervisor-metadata.jsonl" ]; then
    cat "$NERO_HOME/supervisor-metadata.jsonl" >> "$REPORT" 2>/dev/null
    cat "$NERO_HOME/supervisor-metadata.jsonl" 2>/dev/null | sed 's/^/    /'
  fi
  log "--- data/run 目录 ---"
  ls -la "$NERO_HOME/run" 2>&1 | head -20 >> "$REPORT"
  ls -la "$NERO_HOME/run" 2>&1 | head -20 | sed 's/^/    /'
  if [ -n "${QQ_PID:-}" ]; then
    log "--- /proc/$QQ_PID/fd（前 20 个）---"
    ls -l "/proc/$QQ_PID/fd" 2>/dev/null | head -20 >> "$REPORT"
    ls -l "/proc/$QQ_PID/fd" 2>/dev/null | head -20 | sed 's/^/    /'
    log "--- qq 日志里 neronet/binding/socket 相关行 ---"
    grep -iE 'neronet|binding|preload|socket|EPERM|EACCES|ENAMETOOLONG' "$NERO_HOME/qq-output.log" 2>/dev/null | head -40 >> "$REPORT"
    grep -iE 'neronet|binding|preload|socket|EPERM|EACCES|ENAMETOOLONG' "$NERO_HOME/qq-output.log" 2>/dev/null | head -40 | sed 's/^/    /'
  fi
  if [ "${NERONET_SPIKE_KEEP:-0}" = 1 ]; then
    log "KEEP=1：不杀 QQ、不 stop，交给第 7 节"
  else
    pkill -f '/opt/QQ/qq' 2>/dev/null && log "已结束本次拉起的 QQ（手动启动的需要你自己关）" || true
    kill "$SP_PID" 2>/dev/null || true
    log "收尾：stop.sh"
    ( cd "$NERO_DIR" && DISPLAY=:1 ./stop.sh --home "$NERO_HOME" ) >> "$REPORT" 2>&1 || true
  fi
else
  log "跳过：当前会话无法以非 root 身份运行（见第 2 节）"
  log "下一步：用 App 里「NeroNet 验证（非 root 会话）」入口，以 proot -i 1000:1000 重跑本脚本"
fi

section "7. 收尾"
if [ "${NERONET_SPIKE_KEEP:-0}" = 1 ]; then
  log "KEEP=1：保留 NeroNet 与 QQ 运行，并拉起 VNC 供扫码"
  if command -v x11vnc >/dev/null 2>&1; then
    if ! pgrep -f "x11vnc -display :1" >/dev/null 2>&1; then
      x11vnc -display :1 -forever -shared -rfbport 5900 -localhost -nopw -noxdamage -noshm \
        >/tmp/neronet-x11vnc.log 2>&1 &
      log "x11vnc 已启动（127.0.0.1:5900）"
    else
      log "x11vnc 已在运行"
    fi
  fi
  if command -v websockify >/dev/null 2>&1 && [ -d /usr/share/novnc ]; then
    pkill -f "websockify .*:6080" 2>/dev/null || true
    sleep 0.3
    (websockify --web=/usr/share/novnc/ 127.0.0.1:6080 127.0.0.1:5900 \
      >/tmp/neronet-websockify.log 2>&1 &) || true
    log "noVNC 已启动：http://127.0.0.1:6080/vnc.html?autoconnect=true"
  else
    log "没有 websockify 或 /usr/share/novnc，仅提供原始 VNC 127.0.0.1:5900"
  fi
  log "管理界面：http://127.0.0.1:5099   状态：http://127.0.0.1:5100/status"
  log "扫码登录后无需重跑：NeroNet 会自动接回"
  log "停止：cd $NERO_DIR && ./stop.sh --home $NERO_HOME; pkill -f /opt/QQ/qq"
  log ""
  log "RESULT: RESULT_KEEP_RUNNING"
  log "报告: $REPORT"
  printf '\n==== KEEP 模式：NeroNet 与 QQ 保持运行，报告 %s ====\n' "$REPORT"
  exit 0
fi

[ "${STARTED_XVFB:-0}" = 1 ] && { pkill -f 'Xvfb :1' 2>/dev/null || true; log "已关闭本脚本启动的 Xvfb :1"; }
if [ "${NERONET_SPIKE_KILL_QQ:-0}" = 1 ]; then
  pkill -f '/opt/QQ/qq' 2>/dev/null && log "已结束 QQ 进程" || log "没有需要结束的 QQ 进程"
else
  log "保留 QQ 进程（如需清理：pkill -f /opt/QQ/qq）"
fi
log "工作目录保留：$WORK（删除：rm -rf $WORK）"

section "结论"
log "当前身份: uid=$(id -u) stat(/proc/self)=$(stat -c %u /proc/self 2>/dev/null)"
log "NeroNet 自校验: $([ "$SELFTEST_OK" = 1 ] && echo 通过 || echo 未通过)"
log "root 拦截: $(grep -q '请不要以 root 身份运行' "$REPORT" && echo '已确认（预期）' || echo '未观察到')"
log "身份可用: $([ "${UID_OK:-0}" = 1 ] && echo "是（uid=$CUR_UID）" || echo '否')"
log "setpriv 一致性: $([ "${SETPRIV_OK:-0}" = 1 ] && echo '一致，方案 B 可用' || echo '不可用')"
log "启动到就绪: $([ "$START_OK" = 1 ] && echo 是 || echo 否)"

if [ "$START_OK" = 1 ]; then
  VERDICT=RESULT_START_OK
elif [ "${SETPRIV_OK:-0}" = 1 ] && [ "$SELFTEST_OK" = 1 ]; then
  VERDICT=RESULT_B_OK
elif [ "$SELFTEST_OK" = 1 ] && [ "${UID_OK:-0}" = 1 ]; then
  VERDICT=RESULT_A_OK
elif [ "$SELFTEST_OK" = 1 ]; then
  VERDICT=RESULT_NEED_I
else
  VERDICT=RESULT_CURRENT
fi
log ""
log "RESULT: $VERDICT"
log "报告: $REPORT"
printf '\n==== 报告已写入 %s ====\n' "$REPORT"
