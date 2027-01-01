import { spawn } from "node:child_process";
import http from "node:http";
import process from "node:process";
import { Worker } from "node:worker_threads";
import next from "next";
import { WebSocket, WebSocketServer } from "ws";
import { botNetwork } from "./lib/coop/bindings.ts";
import { chatConfig } from "./lib/coop/chat-config.ts";
import { registerChatLog } from "./lib/coop/chat-log-reader.ts";
import { attachGateway, socketPath } from "./lib/coop/gateway.ts";
import { createRuntime } from "./lib/coop/runtime.ts";
import { restartWorkflow } from "./lib/workflow-restart.ts";
import { createInputReleaseTracker } from "./lib/rfb-input.mjs";
import { createRemoteActivity } from "./lib/remote-activity.mjs";
import { expectedOrigin, forwardedProtocol, parseRemotePath } from "./lib/remote-path.mjs";

const listenHost = process.env.HOSTNAME || "0.0.0.0";
const listenPort = Number.parseInt(process.env.PORT || "3000", 10);
const repositoryRoot = process.env.BEIDOU_REPOSITORY_ROOT;

if (!repositoryRoot) throw new Error("BEIDOU_REPOSITORY_ROOT 未配置。");

const app = next({ dev: false, hostname: listenHost, port: listenPort });
await app.prepare();
// Pass credentials only to opted-in workers, never to spawned workbench jobs.
const chat = { dev: chatConfig("dev", process.env), live: chatConfig("live", process.env) };
delete process.env.BEIDOU_CHAT_API_KEY;
const handle = app.getRequestHandler();
const sessions = new Set();
const markRemoteInput = createRemoteActivity(repositoryRoot);
const webSocketServer = new WebSocketServer({ noServer: true, perMessageDeflate: false, maxPayload: 1024 * 1024 });

function writeTunnelFrame(stream, payload) {
  const data = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  const header = Buffer.allocUnsafe(4);
  header.writeUInt32BE(data.length);
  stream.cork();
  stream.write(header);
  if (data.length) stream.write(data);
  stream.uncork();
}

function rejectUpgrade(socket, status, message) {
  const body = `${message}\n`;
  socket.end(
    `HTTP/1.1 ${status}\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`,
  );
}

function authenticated(request) {
  return new Promise((resolve, reject) => {
    const authenticationRequest = http.request(
      {
        host: "127.0.0.1",
        port: listenPort,
        path: "/api/session",
        method: "GET",
        headers: {
          cookie: request.headers.cookie || "",
          host: request.headers.host || "localhost",
          "x-forwarded-proto": forwardedProtocol(request),
        },
      },
      (response) => {
        const chunks = [];
        response.on("data", (chunk) => chunks.push(chunk));
        response.on("end", () => {
          if (response.statusCode !== 200) return resolve(false);
          try {
            resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")).authenticated === true);
          } catch (error) {
            reject(error);
          }
        });
      },
    );
    authenticationRequest.on("error", reject);
    authenticationRequest.end();
  });
}

const server = http.createServer((request, response) => {
  if (botNetwork(request)) return response.writeHead(403).end();
  return handle(request, response);
});
const runtime = createRuntime(repositoryRoot);
const gateway = attachGateway(server, runtime, { root: repositoryRoot, authenticated });
runtime.attach(gateway);
server.on("upgrade", (request, socket, head) => {
  if (socketPath(request.url)) return;
  if (botNetwork(request)) return rejectUpgrade(socket, "403 Forbidden", "协作网络不提供远程控制。");
  let upgraded = false;
  void (async () => {
    if (shuttingDown) return rejectUpgrade(socket, "503 Service Unavailable", "Web 控制台正在停止。");
    const role = parseRemotePath(request.url);
    if (!role) return rejectUpgrade(socket, "404 Not Found", "远程控制路径不存在。");
    if (!request.headers.origin || request.headers.origin !== expectedOrigin(request)) {
      return rejectUpgrade(socket, "403 Forbidden", "远程控制请求来源无效。");
    }

    let authorized;
    try {
      authorized = await authenticated(request);
    } catch (error) {
      console.error("远程控制认证失败", error);
      return rejectUpgrade(socket, "503 Service Unavailable", "暂时无法核验控制台会话。");
    }
    if (!authorized) return rejectUpgrade(socket, "401 Unauthorized", "控制台会话未认证。");
    if (shuttingDown) return rejectUpgrade(socket, "503 Service Unavailable", "Web 控制台正在停止。");

    webSocketServer.handleUpgrade(request, socket, head, (webSocket) => {
    upgraded = true;
    sessions.add(webSocket);
    const command = spawn(`${repositoryRoot}/workbenches/workbench`, [role, "remote"], {
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stderr = "";
    let stopping = false;
    let alive = true;
    let checkingSession = false;
    const inputRelease = createInputReleaseTracker(() => markRemoteInput(role));

    const stop = () => {
      if (stopping) return;
      stopping = true;
      if (!command.stdin.writable) return;
      inputRelease.renewHeld();
      const releaseFrames = inputRelease.releaseFrames();
      if (!releaseFrames) console.error(`远程控制 ${role} 的 RFB 输入流不完整；关闭当前会话。`);
      else for (const frame of releaseFrames) writeTunnelFrame(command.stdin, frame);
      writeTunnelFrame(command.stdin, Buffer.alloc(0));
      command.stdin.end();
    };

    const heartbeat = setInterval(async () => {
      if (!alive) {
        webSocket.terminate();
        return;
      }
      alive = false;
      webSocket.ping();
      if (!stopping && webSocket.readyState === WebSocket.OPEN && command.stdin.writable) inputRelease.renewHeld();
      if (checkingSession) return;
      checkingSession = true;
      try {
        if (!(await authenticated(request))) webSocket.close(1008, "控制台会话已失效。");
      } catch (error) {
        console.error(`远程控制 ${role} 会话复核失败`, error);
      } finally {
        checkingSession = false;
      }
    }, 5000);
    heartbeat.unref();

    command.stdout.on("data", (chunk) => {
      if (webSocket.readyState !== WebSocket.OPEN) return;
      if (webSocket.bufferedAmount > 8 * 1024 * 1024) {
        webSocket.close(1013, "远程画面发送积压，请重新连接。");
        return;
      }
      webSocket.send(chunk, { binary: true });
    });
    command.stderr.on("data", (chunk) => {
      if (stderr.length < 4096) stderr += chunk.toString("utf8").slice(0, 4096 - stderr.length);
    });
    command.on("error", (error) => {
      stderr ||= error.message;
      if (webSocket.readyState === WebSocket.OPEN) webSocket.close(1011, "无法启动远程控制。");
    });
    command.on("close", (code) => {
      clearInterval(heartbeat);
      sessions.delete(webSocket);
      if (code !== 0 && stderr.trim()) console.error(`远程控制 ${role} 退出`, stderr.trim());
      if (webSocket.readyState === WebSocket.OPEN) webSocket.close(code === 0 ? 1000 : 1011, "远程控制已结束。");
    });
    webSocket.on("pong", () => {
      alive = true;
    });
    command.stdin.on("error", (error) => {
      if (error.code !== "EPIPE" && error.code !== "ERR_STREAM_DESTROYED") {
        console.error(`远程控制 ${role} 输入流失败`, error);
      }
      if (webSocket.readyState === WebSocket.OPEN) webSocket.close(1011, "远程控制输入流已关闭。");
    });
    webSocket.on("message", (data, isBinary) => {
      if (!isBinary) {
        webSocket.close(1003, "远程控制只接受二进制 RFB 数据。");
        return;
      }
      const payload = Buffer.isBuffer(data) ? data : Array.isArray(data) ? Buffer.concat(data) : Buffer.from(data);
      if (!payload.length) {
        webSocket.close(1003, "远程控制不接受空 RFB 数据帧。");
        return;
      }
      if (!command.stdin.writable) {
        webSocket.close(1011, "远程控制输入流已关闭。");
        return;
      }
      inputRelease.observe(payload);
      writeTunnelFrame(command.stdin, payload);
    });
    webSocket.on("close", stop);
    webSocket.on("error", stop);
    });
  })().catch((error) => {
    console.error("远程控制升级失败", error);
    if (!socket.destroyed && upgraded) socket.destroy();
    else if (!socket.destroyed) rejectUpgrade(socket, "400 Bad Request", "远程控制请求无效。");
  });
});

let shuttingDown = false;
const coordinators = new Set();

function startCoordinator(environment) {
  if (shuttingDown) return;
  const worker = new Worker(new URL("./lib/fleet/worker.ts", import.meta.url), {
    workerData: { root: repositoryRoot, environment, chat: chat[environment] },
  });
  runtime.addWorker(environment, worker);
  if (chat[environment]) registerChatLog(environment, worker, chat[environment].model);
  coordinators.add(worker);
  worker.on("error", error => console.error(`[botfleet:${environment}] 协调线程异常`, error));
  worker.once("exit", () => {
    coordinators.delete(worker);
    if (!shuttingDown) setTimeout(() => startCoordinator(environment), 10_000).unref();
  });
}

function startCatalog() {
  if (shuttingDown) return;
  const worker = new Worker(new URL("./lib/catalog/worker.ts", import.meta.url));
  coordinators.add(worker);
  worker.on("message", request => {
    if (!shuttingDown) void restartWorkflow(request).catch(error => console.error("工作流重启未受理", error));
  });
  worker.on("error", error => console.error("[catalog] 角色档案线程异常", error));
  worker.once("exit", () => {
    coordinators.delete(worker);
    if (!shuttingDown) setTimeout(startCatalog, 10_000).unref();
  });
}

function shutdown() {
  if (shuttingDown) return;
  shuttingDown = true;
  for (const worker of coordinators) worker.postMessage("stop");
  for (const session of sessions.values()) session.close(1001, "Web 控制台正在停止。");
  runtime.close();
  void gateway.close();
  setInterval(() => {
    if (!sessions.size && !coordinators.size) process.exit(0);
  }, 50);
  setTimeout(() => process.exit(1), 5000).unref();
}

process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
server.listen(listenPort, listenHost, () => {
  console.log(`Web 控制台监听 ${listenHost}:${listenPort}`);
  startCoordinator("dev");
  startCoordinator("live");
  startCatalog();
});
