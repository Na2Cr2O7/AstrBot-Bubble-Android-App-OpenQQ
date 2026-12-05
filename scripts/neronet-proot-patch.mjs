#!/usr/bin/env node
/**
 * NeroNet 的 PRoot 兼容补丁。
 *
 * 背景：NeroNet 用两个 /proc 事实来"认领"自己的 QQ 进程，而这两处在 PRoot 里都是假象：
 *   1. `/proc/<pid>` 的 uid —— PRoot 的 fake identity 只翻译文件系统 stat，不翻译 /proc，
 *      所以 guest 里 getuid()=1000 而 /proc/<pid> 仍显示宿主 uid(0)，`own()` 永远 false。
 *   2. `/proc/<pid>/maps` 里是**宿主路径**（/data/data/.../installed-rootfs/ubuntu/root/...），
 *      而 `mapsFile()` 拿它和 guest 路径比，永远不相等 → 组件被当成"另一个版本"。
 *
 * 补丁只在这两个函数里加兜底，由环境变量控制，未设置时行为与原版完全一致：
 *   NERONET_PROOT_COMPAT=1        让 own() 跳过 uid 比较（后续还有 exe/命令行等过滤）
 *   NERONET_PROOT_ROOTFS=<host>   maps 里的宿主路径按该前缀还原成 guest 路径再比较
 *
 * 用法：node neronet-proot-patch.mjs <NeroNet 包目录>
 * 会同步更新包内 SHA256SUMS.txt 中 app/index.mjs 的校验和（启动前会强制校验）。
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const pkgDir = process.argv[2];
if (!pkgDir) {
  console.error('用法: node neronet-proot-patch.mjs <NeroNet 包目录>');
  process.exit(2);
}

const bundlePath = path.join(pkgDir, 'app', 'index.mjs');
const sumsPath = path.join(pkgDir, 'SHA256SUMS.txt');
const original = fs.readFileSync(bundlePath, 'utf8');
let src = original;
const changes = [];

// ---- 补丁 1：own() 跳过 /proc uid 比较 -------------------------------------
const ownAnchor = 'return fs4.statSync(`/proc/${pid2}`).uid === process.getuid();';
const ownPatched =
  'if (process.env.NERONET_PROOT_COMPAT === "1")\n' +
  '                    return true;\n' +
  '                ' +
  ownAnchor;

const ownHits = src.split(ownAnchor).length - 1;
const ownPatchedAlready = src.includes('NERONET_PROOT_COMPAT');
if (ownPatchedAlready) {
  changes.push('own() 已打过补丁，跳过');
} else if (ownHits === 1) {
  src = src.replace(ownAnchor, ownPatched);
  changes.push('own() 增加 NERONET_PROOT_COMPAT 兜底');
} else {
  console.error(`补丁 1 锚点匹配到 ${ownHits} 处，拒绝修改（版本不匹配？）`);
  process.exit(3);
}

// ---- 补丁 2：mapsFile() 把宿主路径还原成 guest 路径再比较 ------------------
const mapsRe =
  /function mapsFile\(pid2, file\) \{[\s\S]*?\n\}\n(?=function mapsBaseName)/;
const mapsPatchedAlready = src.includes('neronetProotGuestPath');
if (mapsPatchedAlready) {
  changes.push('mapsFile() 已打过补丁，跳过');
} else if (mapsRe.test(src)) {
  const helper = [
    'function neronetProotGuestPath(p2) {',
    '    const root = process.env.NERONET_PROOT_ROOTFS;',
    '    if (!root || !p2)',
    '        return p2;',
    '    const prefix = root.endsWith("/") ? root : root + "/";',
    '    return p2.startsWith(prefix) ? "/" + p2.slice(prefix.length) : p2;',
    '}',
    'function mapsFile(pid2, file) {',
    '    try {',
    '        const wanted = fs4.realpathSync(file);',
    '        return fs4.readFileSync(`/proc/${pid2}/maps`, "utf8").split("\\n").some((line) => {',
    '            const mapped = line.split(/\\s+/).slice(5).join(" ");',
    '            return mapped === wanted || neronetProotGuestPath(mapped) === wanted;',
    '        });',
    '    }',
    '    catch {',
    '        return false;',
    '    }',
    '}',
    '',
  ].join('\n');
  src = src.replace(mapsRe, helper);
  changes.push('mapsFile() 增加宿主路径还原（NERONET_PROOT_ROOTFS）');
} else if (src.includes('neronetProotGuestPath')) {
  changes.push('mapsFile() 已打过补丁，跳过');
} else {
  console.error('补丁 2 锚点未匹配，拒绝修改（版本不匹配？）');
  process.exit(4);
}

if (src === original) {
  console.log('无需修改（补丁已存在）');
  process.exit(0);
}

fs.writeFileSync(bundlePath, src);

// ---- 同步 SHA256SUMS.txt ---------------------------------------------------
const sha = crypto.createHash('sha256').update(fs.readFileSync(bundlePath)).digest('hex');
const sums = fs.readFileSync(sumsPath, 'utf8');
const lines = sums.split('\n').map((line) => {
  if (/(^|[* ])app\/index\.mjs$/.test(line.trim()) || line.trim().endsWith('*app/index.mjs')) {
    return `${sha} *app/index.mjs`;
  }
  return line;
});
fs.writeFileSync(sumsPath, lines.join('\n'));

console.log('已应用：');
for (const c of changes) console.log(`  - ${c}`);
console.log(`app/index.mjs sha256 = ${sha}`);
console.log(`maps 中宿主路径前缀请用 NERONET_PROOT_ROOTFS 传入（例如 /data/data/<pkg>/files/usr/var/lib/proot-distro/installed-rootfs/ubuntu）`);
