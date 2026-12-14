import { mkdir, realpath, rename, rm, writeFile } from "node:fs/promises";
import path from "node:path";
import { parseRole } from "./contracts.ts";
import { botctlProgram, runText } from "./processes.ts";
import { positiveInt32 } from "./quick-actions.ts";

export class WorkbenchExistsError extends Error {}

export function parseCreation(value: unknown) {
  if (!value || typeof value !== "object" || Array.isArray(value) ||
      Object.keys(value).some(key => !["environment", "name", "username", "password", "characterId"].includes(key))) {
    throw new Error("工作台创建参数无效。");
  }
  const { environment, name, username, password, characterId } = value as Record<string, unknown>;
  if (typeof environment !== "string" || typeof name !== "string" || name.length > 255) {
    throw new Error("请选择分区并填写工作台名称（最多 255 个字符）。");
  }
  const role = parseRole(environment, name);
  const invalid = /[\p{Cc}\p{Cs}]/u;
  if (typeof username !== "string" || !username.trim() || invalid.test(username) ||
      (password !== undefined && (typeof password !== "string" || invalid.test(password)))) {
    throw new Error("请填写游戏账号，账号和密码不能包含控制字符。");
  }
  if (!positiveInt32(characterId)) throw new Error("角色 ID 须为 1 到 2147483647 之间的整数。");
  return { role, account: { username, character_id: characterId, ...(password ? { password } : {}) } };
}

export async function createWorkbench({ role, account }: ReturnType<typeof parseCreation>) {
  // 与 botctl 一样，即使 Web 从 worktree 运行，也只往主检出的私有目录写入。
  const git = await runText("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"]);
  const common = git.stdout.trimEnd();
  if (git.code !== 0 || !path.isAbsolute(common)) throw new Error("无法定位主检出。");
  let parent = await realpath(path.dirname(common));
  for (const segment of ["private", "workbenches", role.environment]) {
    parent = path.join(/* turbopackIgnore: true */ parent, segment);
    await mkdir(parent, { recursive: true, mode: 0o700 });
    if (await realpath(/* turbopackIgnore: true */ parent) !== parent) throw new Error("工作台目录不能是符号链接。");
  }
  const directory = path.join(parent, role.name);
  try {
    await mkdir(directory, { mode: 0o700 });
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "EEXIST") throw new WorkbenchExistsError("该分区已有同名目录，请更换工作台名称。");
    throw error;
  }
  try {
    await mkdir(path.join(directory, "scripts"));
    const install = await runText(botctlProgram(), ["install", role.id]);
    if (install.code !== 0) throw new Error("机器人邮箱初始化失败。");
    // 工作台列表以 account.json 为准，最后发布，避免展示或启动未初始化完成的角色。
    const temporary = path.join(directory, ".account.tmp");
    await writeFile(temporary, `${JSON.stringify(account)}\n`, { mode: 0o600, flag: "wx" });
    await rename(temporary, path.join(directory, "account.json"));
    return role;
  } catch (error) {
    await rm(directory, { recursive: true });
    throw error;
  }
}
