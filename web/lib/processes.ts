import { execFileSync, spawn } from "node:child_process";
import type { ChildProcess } from "node:child_process";
import { realpathSync } from "node:fs";
import path from "node:path";

export interface ProcessResult<T extends string | Buffer> {
  code: number;
  stdout: T;
  stderr: string;
}

const maximumOutputBytes = 16 * 1024 * 1024;

export function repositoryRoot(): string {
  return process.env.BEIDOU_REPOSITORY_ROOT || path.resolve(process.cwd(), "..");
}

const checkouts = new Map<string, string>();

// 作业重启后，即使第一次查询就是读取延后回执，也必须从主检出取角色目录。
export function mainCheckout() {
  const root = repositoryRoot();
  const cached = checkouts.get(root);
  if (cached) return cached;
  const common = execFileSync("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"],
    { cwd: root, encoding: "utf8", timeout: 5_000, stdio: ["ignore", "pipe", "pipe"] }).trimEnd();
  if (!path.isAbsolute(common)) throw new Error("无法定位主检出。");
  const checkout = realpathSync(path.dirname(common));
  checkouts.set(root, checkout);
  return checkout;
}

export function workbenchProgram(): string {
  return path.join(repositoryRoot(), "workbenches", "workbench");
}

export function signalProcessGroup(child: ChildProcess, signal: NodeJS.Signals): void {
  if (!child.pid) return;
  try {
    process.kill(-child.pid, signal);
  } catch {
    child.kill(signal);
  }
}

export function runProcess(
  file: string,
  args: string[],
  options: { binary?: boolean; timeoutMs?: number } = {},
): Promise<ProcessResult<string | Buffer>> {
  return new Promise((resolve, reject) => {
    const child = spawn(file, args, {
      cwd: repositoryRoot(),
      env: process.env,
      shell: false,
      detached: true,
      stdio: ["ignore", "pipe", "pipe"],
    });
    const stdout: Buffer[] = [];
    const stderr: Buffer[] = [];
    let bytes = 0;
    let timedOut = false;
    let killTimer: ReturnType<typeof setTimeout> | null = null;
    const stop = () => {
      if (killTimer) return;
      signalProcessGroup(child, "SIGTERM");
      killTimer = setTimeout(() => signalProcessGroup(child, "SIGKILL"), 5_000);
      killTimer.unref();
    };
    const timeout = setTimeout(() => {
      timedOut = true;
      stop();
    }, options.timeoutMs ?? 30_000);

    child.stdout.on("data", (chunk: Buffer) => {
      bytes += chunk.length;
      if (bytes > maximumOutputBytes) stop();
      else stdout.push(chunk);
    });
    child.stderr.on("data", (chunk: Buffer) => {
      bytes += chunk.length;
      if (bytes > maximumOutputBytes) stop();
      else stderr.push(chunk);
    });
    child.once("error", (error) => {
      clearTimeout(timeout);
      if (killTimer) clearTimeout(killTimer);
      reject(error);
    });
    child.once("close", (code, signal) => {
      clearTimeout(timeout);
      if (killTimer) clearTimeout(killTimer);
      const errorText = Buffer.concat(stderr).toString("utf8");
      if (timedOut) {
        reject(new Error(`命令等待超过 ${options.timeoutMs ?? 30_000}ms。${errorText ? `\n${errorText}` : ""}`));
        return;
      }
      if (bytes > maximumOutputBytes) {
        reject(new Error("命令输出超过 16 MiB，已停止读取。"));
        return;
      }
      const output = Buffer.concat(stdout);
      resolve({
        code: code ?? (signal ? 128 : 1),
        stdout: options.binary ? output : output.toString("utf8"),
        stderr: errorText,
      });
    });
  });
}

export async function runText(file: string, args: string[], timeoutMs?: number): Promise<ProcessResult<string>> {
  const result = await runProcess(file, args, { timeoutMs });
  return { ...result, stdout: result.stdout as string };
}

export async function runBinary(file: string, args: string[], timeoutMs?: number): Promise<ProcessResult<Buffer>> {
  const result = await runProcess(file, args, { binary: true, timeoutMs });
  return { ...result, stdout: result.stdout as Buffer };
}
