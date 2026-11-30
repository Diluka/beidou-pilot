import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

const dockerfile = await readFile(new URL("../Dockerfile", import.meta.url), "utf8");
const compose = await readFile(new URL("../compose.yaml", import.meta.url), "utf8");
const server = await readFile(new URL("../server.mjs", import.meta.url), "utf8");
const remoteConsole = await readFile(new URL("../app/remote-console.tsx", import.meta.url), "utf8");
const remoteWindow = await readFile(new URL("../app/remote-window.tsx", import.meta.url), "utf8");
const remotePage = await readFile(new URL("../app/remote/[environment]/[name]/page.tsx", import.meta.url), "utf8");

test("Web 运行镜像保留 botctl 所需 Python 与 custom server", () => {
  assert.match(dockerfile, /apk add --no-cache[^\n]*\bpython3\b/);
  assert.match(dockerfile, /COPY package\.json next\.config\.ts server\.mjs/);
  assert.match(dockerfile, /lib\/rfb-input\.mjs/);
  assert.match(dockerfile, /CMD \["node", "server\.mjs"\]/);
});

test("Web Compose 默认不绑定宿主 IP", () => {
  assert.match(compose, /^\s*-\s*"\$\{BEIDOU_WEB_PORT:-3000\}:3000"\s*$/m);
  assert.doesNotMatch(compose, /^\s*-\s*"[^"\n]*(?:\d{1,3}\.){3}\d{1,3}[^"\n]*:\$\{BEIDOU_WEB_PORT/m);
});

test("远程控制默认内嵌并可迁移到保持连接的独立窗口", () => {
  assert.match(remoteConsole, /window\.open\("", `beidou-remote-\$\{environment\}-\$\{name\}`/);
  assert.match(remoteConsole, /pendingPopup\.current = popup;[\s\S]*disconnect\(\)/);
  assert.match(remoteConsole, /generation !== connectGeneration\.current/);
  assert.match(remoteConsole, /maxInitialConnectAttempts[\s\S]*setAutoConnectTrigger/);
  assert.match(remoteConsole, /popup\.location\.replace\(popupUrl\)/);
  assert.match(remoteWindow, /<RemoteConsole[\s\S]*autoConnect detached/);
  assert.match(remotePage, /parseRole\(environment, name\)/);
});

test("RFB 网关处理升级异常与已关闭的子进程输入流", () => {
  assert.match(server, /command\.stdin\.on\("error"/);
  assert.match(server, /if \(!command\.stdin\.writable\)/);
  assert.match(server, /if \(!payload\.length\)[\s\S]*不接受空 RFB 数据帧/);
  assert.match(server, /inputRelease\.observe\(payload\)/);
  assert.match(server, /releaseFrames\(\)[\s\S]*writeTunnelFrame\(command\.stdin, frame\)[\s\S]*writeTunnelFrame\(command\.stdin, Buffer\.alloc\(0\)\)[\s\S]*command\.stdin\.end\(\)/);
  assert.doesNotMatch(server, /command\.kill\(/);
  assert.doesNotMatch(server, /detached:\s*true/);
  assert.doesNotMatch(server, /process\.kill\(-command\.pid/);
  assert.match(server, /if \(shuttingDown\)[\s\S]*await authenticated\(request\)[\s\S]*if \(shuttingDown\)/);
  assert.match(server, /if \(!sessions\.size\) process\.exit\(0\)/);
  assert.doesNotMatch(server, /server\.close\(\(\) => process\.exit/);
  assert.match(server, /\}\)\(\)\.catch\(\(error\) =>/);
});
