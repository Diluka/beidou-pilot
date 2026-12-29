import { randomUUID } from "node:crypto";
import fs from "node:fs";
import path from "node:path";

// The Linux Web container shares the repository with the host. Pin each
// directory before descending so a replaced link cannot redirect a write.
function publish(root, role, second) {
  const flags = fs.constants.O_DIRECTORY | fs.constants.O_NOFOLLOW | fs.constants.O_RDONLY;
  const directories = [];
  try {
    let folder = root;
    for (const segment of ["private", "workbenches", ...role.split("/"), "bot"]) {
      const fd = fs.openSync(path.join(folder, segment), flags);
      directories.push(fd);
      folder = `/proc/self/fd/${fd}`;
    }
    const file = path.join(folder, "remote-input");
    const stat = fs.lstatSync(file, { throwIfNoEntry: false });
    if (stat && !stat.isFile()) throw new Error("远控活动路径不是普通文件");
    const temporary = `${file}.${randomUUID()}.tmp`;
    try {
      fs.writeFileSync(temporary, `${second}\n`, { flag: "wx", mode: 0o600 });
      fs.renameSync(temporary, file);
    } finally {
      fs.rmSync(temporary, { force: true });
    }
  } finally {
    for (const fd of directories) fs.closeSync(fd);
  }
}

export function createRemoteActivity(root) {
  const marked = new Set();
  let second;
  // The caller supplies the validated dev/NAME or live/NAME from parseRemotePath.
  return (role) => {
    const now = Math.floor(Date.now() / 1000);
    if (second !== now) {
      second = now;
      marked.clear();
    }
    if (marked.has(role)) return;
    marked.add(role);
    try {
      publish(root, role, now);
    } catch (error) {
      // Workbenches without a bot mailbox still support normal remote input.
      if (error.code !== "ENOENT") console.warn(`远程控制 ${role} 无法记录输入时间`, error);
    }
  };
}
