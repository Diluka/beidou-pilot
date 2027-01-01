import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";

const dockerfile = await readFile(new URL("../Dockerfile", import.meta.url), "utf8");
const compose = await readFile(new URL("../compose.yaml", import.meta.url), "utf8");
const server = await readFile(new URL("../server.mjs", import.meta.url), "utf8");
const remoteConsole = await readFile(new URL("../app/remote-console.tsx", import.meta.url), "utf8");
const remoteWindow = await readFile(new URL("../app/remote-window.tsx", import.meta.url), "utf8");
const remotePage = await readFile(new URL("../app/remote/[environment]/[name]/page.tsx", import.meta.url), "utf8");
const dashboard = await readFile(new URL("../app/dashboard.tsx", import.meta.url), "utf8");
const styles = await readFile(new URL("../app/globals.css", import.meta.url), "utf8");
const sessionRoute = await readFile(new URL("../app/api/session/route.ts", import.meta.url), "utf8");
const workbench = await readFile(new URL("../../workbenches/workbench", import.meta.url), "utf8");

test("Web 运行镜像保留宿主工具与 custom server", () => {
  assert.match(dockerfile, /apk add [^\n]*\bpython3\b/);
  assert.match(dockerfile, /COPY package\.json next\.config\.ts server\.mjs/);
  assert.match(dockerfile, /^COPY .*lib\/ \.\/lib\/$/m);
  assert.match(dockerfile, /CMD \["node", "server\.mjs"\]/);
});

test("Web 用独立源码上下文编译 IMG 库，不复用宿主构建产物", async () => {
  const ci = await readFile(new URL("../../.github/workflows/ci.yml", import.meta.url), "utf8");
  assert.match(compose, /additional_contexts:\s+imgsrc: \.\.\/shared\/img\s/);
  assert.match(ci, /--build-context imgsrc=shared\/img\s/);
  assert.match(ci, /make -C shared\/img build\/libbeidou-img\.so\s+pnpm --dir web test/);
  assert.deepEqual(dockerfile.match(/^COPY --from=(?:imgsrc|notices) .+$/gm), [
    "COPY --from=imgsrc Makefile ImgResources.cpp ImgResources.h ImgKeys.cpp ./",
    "COPY --from=notices LICENSE NOTICE /usr/share/licenses/beidou-pilot/",
  ]);
  const runtime = dockerfile.split(" AS runtime\n")[1];
  assert.match(runtime, /^ENV BEIDOU_IMG_LIBRARY=\/\S+\/libbeidou-img\.so$/m);
  assert.match(runtime, /^COPY --from=\S+ \S+\/libbeidou-img\.so \$\{BEIDOU_IMG_LIBRARY\}$/m);
});

test("Web Compose 默认不绑定宿主 IP", () => {
  assert.match(compose, /^\s*-\s*"\$\{BEIDOU_WEB_PORT:-3000\}:3000"\s*$/m);
  assert.doesNotMatch(compose, /^\s*-\s*"[^"\n]*(?:\d{1,3}\.){3}\d{1,3}[^"\n]*:\$\{BEIDOU_WEB_PORT/m);
});

test("Web 工作台构建包含 Buildx 并按需继承代理", () => {
  assert.match(dockerfile, /docker-buildx \/usr\/local\/libexec\/docker\/cli-plugins\/docker-buildx/);
  assert.match(dockerfile, /ENV DOCKER_CONFIG=\/tmp\/docker-config/);
  for (const variable of ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"]) {
    assert.match(compose, new RegExp(`${variable}: "\\$\\{BEIDOU_BUILD_${variable}:-\\}"`));
  }
  assert.equal(workbench.match(/--build-arg ALL_PROXY/g)?.length, 2);
});

test("Web 登录会话持久化并在重新打开控制台时续期", () => {
  assert.match(compose, /BEIDOU_WEB_SESSION_FILE: \/var\/lib\/beidou-web\/sessions\.json/);
  assert.match(compose, /source: "\$\{BEIDOU_WEB_STATE_DIR:\?设置 Web 持久状态目录\}"/);
  assert.match(sessionRoute, /state\.authenticated && value/);
  assert.match(sessionRoute, /httpOnly: true/);
  assert.match(sessionRoute, /sameSite: "strict"/);
  assert.match(sessionRoute, /secure: isSecureRequest\(request\)/);
  assert.match(sessionRoute, /path: "\/"/);
  assert.match(sessionRoute, /maxAge: sessionCookieMaxAge/);
});

test("工作台列表后台刷新保持稳定并默认显示常驻服", () => {
  assert.match(dashboard, /useState<Environment>\("live"\)/);
  assert.match(dashboard, /useRef<Environment>\("live"\)/);
  assert.doesNotMatch(dashboard, /rolesLoading|setRolesLoading/);
  assert.match(dashboard, /const displayStatus: RoleDisplayStatus = activeJob \? "loading" : role\.status/);
  assert.ok(dashboard.indexOf(">常驻服</button>") < dashboard.indexOf(">开发服</button>"));
});

test("切换工作台时显示各自的作业与构建日志", () => {
  assert.match(dashboard, /useState<Record<string, Job>>\(\{\}\)/);
  assert.match(dashboard, /const job = selectedId \? jobs\[selectedId\] \?\? null : null/);
  assert.match(dashboard, /const roleJob = jobs\[role\.id\]/);
  assert.match(dashboard, /\[response\.job\.role\]: response\.job/);
  assert.match(dashboard, /await Promise\.all\(jobIds\.map/);
  assert.match(dashboard, /window\.setTimeout\(\(\) => void poll\(\), 1000\)/);
  assert.doesNotMatch(dashboard, /window\.setInterval/);
  assert.doesNotMatch(dashboard, /const \[job, setJob\]/);
});

test("快捷指令按标签页组织：目的地输入、参照物移动、战斗及其它指令", () => {
  assert.match(dashboard, /botCommandAvailability\(selectedStatus\?\.bot \?\? null\)/);
  assert.match(dashboard, /window\.setTimeout\(\(\) => void poll\(\), 7_000\)/);
  assert.match(dashboard, /botReady: botAvailability\.enabled/);
  assert.match(dashboard, /<DestinationForm disabled=\{!availability\.botCommands\} mapOnly=\{quick\.mapUnavailable\}/);
  assert.match(dashboard, /<MoveForm disabled=\{!availability\.move\}/);
  assert.match(dashboard, /<CombatForm disabled=\{!availability\.combat\}/);
  assert.match(dashboard, /id: "hunt", label: "狩猎"/);
  assert.match(dashboard, /<HuntForm[\s\S]*submitAction\(\{ action: "hunt", \.\.\.preference \}\)/);
  assert.match(dashboard, /<QuestList/);
  assert.match(dashboard, /action: "bot"/);
  assert.match(dashboard, /role="tablist"/);
  assert.match(dashboard, /aria-selected=\{quickTab === id\}/);
  assert.match(dashboard, /\{botAvailability\.message\}/);
});

test("停止按钮独立于快捷指令标签容器", () => {
  assert.match(dashboard, /<div className="panel-heading command-heading">/);
  assert.match(dashboard, /<div className="command-stop">/);
  assert.match(dashboard, />停止<\/button>/);
  assert.ok(dashboard.indexOf(">停止</button>") < dashboard.indexOf('className="command-tabs"'),
    "停止按钮应位于标签容器之前，保持独立操作");
});

test("客户端与机器人状态分开；停止回执和自动恢复提示显示在快捷指令顶部", () => {
  assert.match(dashboard, /客户端：\{selectedStatusText\}/);
  assert.match(dashboard, /controllerStatus\(selectedStatus\?\.bot/);
  const area = dashboard.slice(dashboard.indexOf('className="panel-heading command-heading"'), dashboard.indexOf('className="command-tabs"'));
  assert.match(area, /disabled=\{!availability\.idle\}.*submitAction\(\{ action: "idle" \}\)/);
  assert.match(area, /role="status"[\s\S]*idle\.message[\s\S]*idle\.recovery[\s\S]*自动恢复[\s\S]*script status[\s\S]*启动主控/);
  assert.doesNotMatch(dashboard, /script start/);
  assert.match(dashboard, /submitAction\(\{ action: "bot-start" \}\)/);
});

test("长帧导致原生采样中断时，页头和目标面板使用同一过期状态", () => {
  assert.match(dashboard, /data\?\.running === true && stale\) return "运行中 · 原生采样过期"/);
  assert.match(dashboard, /<GoalPanel goal=\{goal\} stale=\{sampleStale\}/);
  assert.match(dashboard, /当前角色尚未重新确认.*自动更新/);
});

test("工作台作业最终结果使用明显的成功或失败提示", () => {
  assert.match(dashboard, /job\.status === "accepted".*狩猎请求已受理/);
  assert.match(styles, /\.job-result\.accepted,/);
  assert.match(dashboard, /title: `\$\{operation\}成功`, icon: "✓"/);
  assert.match(dashboard, /title: `\$\{operation\}失败`, icon: "!"/);
  assert.match(dashboard, /className=\{`job-result \$\{job\.status\}`\}/);
  assert.match(dashboard, /role="status" aria-live="polite" aria-atomic="true"/);
  assert.match(dashboard, /退出码 \{job\.exitCode\}/);
  assert.match(styles, /\.job-result\.succeeded \{[\s\S]*border-color: #73d95c/);
  assert.match(styles, /\.job-result\.failed \{[\s\S]*border-color: var\(--danger\)/);
});

test("远程控制默认内嵌并允许同一工作台建立多个独立会话", () => {
  assert.match(remoteConsole, /window\.open\(popupUrl, `beidou-remote-\$\{environment\}-\$\{name\}`/);
  assert.match(remoteConsole, /generation !== connectGeneration\.current/);
  assert.doesNotMatch(remoteConsole, /pendingPopup|input_busy|一次只允许一个浏览器/);
  assert.match(remoteWindow, /<RemoteConsole[\s\S]*autoConnect detached/);
  assert.doesNotMatch(remoteWindow, /window\.close\(/);
  assert.match(remoteConsole, /window\.addEventListener\("pagehide", release\)/);
  assert.match(remotePage, /parseRole\(environment, name\)/);
  assert.match(server, /sessions\.add\(webSocket\)/);
  assert.doesNotMatch(server, /sessions\.has\(role\)|sessions\.set\(role|input_busy/);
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
  assert.match(server, /if \(!sessions\.size && !coordinators\.size\) process\.exit\(0\)/);
  assert.doesNotMatch(server, /server\.close\(\(\) => process\.exit/);
  assert.match(server, /\}\)\(\)\.catch\(\(error\) =>/);
});
