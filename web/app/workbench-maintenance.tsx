"use client";

import { useEffect, useRef, useState } from "react";
import type { WorkbenchSummary } from "@/lib/contracts";

type Action = "repair" | "archive";
type Result = { action: Action; backup: string | null; changes: string[] };

export default function WorkbenchMaintenance({ role, busy, onComplete, onClose }: {
  role: WorkbenchSummary;
  busy: boolean;
  onComplete: (action: Action) => Promise<void>;
  onClose: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [deleting, setDeleting] = useState(false);
  const [confirmation, setConfirmation] = useState("");
  const [pending, setPending] = useState(false);
  const [result, setResult] = useState<Result | null>(null);
  const [error, setError] = useState("");
  const blocked = busy ? "请等当前作业结束后再操作。" : role.running ? "请先退出该工作台的客户端。" :
    role.status !== "stopped" ? "无法确认客户端已停止，请刷新工作台列表。" : null;

  useEffect(() => { dialog.current?.showModal(); }, []);

  async function submit(action: Action) {
    if (pending || blocked || result || (action === "archive" && confirmation !== role.name)) return;
    setPending(true);
    setError("");
    try {
      const response = await fetch(`/api/workbenches/${role.environment}/${encodeURIComponent(role.name)}/maintenance`, {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify(action === "archive" ? { action, confirmation } : { action }),
      });
      const body = await response.json() as ({ ok: true } & Result) | { ok: false; error: { message: string } };
      if (!body.ok) {
        setError(body.error.message);
        return;
      }
      setResult(body);
      try {
        await onComplete(action);
      } catch {
        setError("操作已完成，列表更新失败，请手动刷新。无需重复提交。");
      }
    } catch {
      setError("没有收到操作结果，请先刷新列表核对工作台状态。");
    } finally {
      setPending(false);
    }
  }

  return <dialog className="workbench-dialog" ref={dialog} aria-labelledby="maintenance-title"
    onCancel={event => { if (pending) event.preventDefault(); }} onClose={onClose}>
    <div className="maintenance-body">
      <header>
        <h2 id="maintenance-title">{result ? result.action === "archive" ? "工作台已删除" : "工作台已重建" :
          deleting ? "删除工作台" : "管理工作台"}</h2>
        <span className="pill">{role.environment === "dev" ? "开发服" : "常驻服"}</span>
      </header>
      <strong className="role-id">{role.id}</strong>
      {result ? <div role="status">
        {result.changes.length ? <ul>{result.changes.map(change => <li key={change}>{change}</li>)}</ul> : <p>配置正常，无需修改。</p>}
        {result.backup && <p>{result.action === "archive" ? "归档" : "原配置备份"}位置（相对工作台根目录）：<br /><code>{result.backup}</code></p>}
      </div> : deleting ? <>
        <p>整个工作台将移入宿主回收目录，包含账号配置、脚本和运行记录。不会删除游戏账号或角色。恢复需由宿主管理员操作。</p>
        <label className="field-label">输入工作台名称「{role.name}」确认删除
          <input value={confirmation} autoComplete="off" autoCapitalize="none" spellCheck={false} disabled={pending}
            onChange={event => setConfirmation(event.target.value)} />
        </label>
      </> : <>
        <section>
          <h3>重建工作台</h3>
          <p>迁移旧配置，修复启动选项和账号文件权限，补齐缺失目录。修改前备份原配置，保留账号绑定、已保存的托管设置、脚本和运行记录。不会重装或启动客户端。</p>
        </section>
        {blocked && <p className="maintenance-blocked">{blocked}</p>}
      </>}
      {error && <p className="error-banner" role="alert">{error}</p>}
      <footer>
        {!result && !deleting && <button className="danger" disabled={pending || !!blocked}
          onClick={() => { setError(""); setDeleting(true); }}>删除工作台</button>}
        <button disabled={pending} onClick={() => dialog.current?.close()}>{result ? "完成" : "取消"}</button>
        {!result && (deleting ? <button className="danger" disabled={pending || !!blocked || confirmation !== role.name}
          onClick={() => void submit("archive")}>{pending ? "删除中…" : "确认删除"}</button> :
          <button className="primary" disabled={pending || !!blocked} onClick={() => void submit("repair")}>
            {pending ? "重建中…" : "重建工作台"}
          </button>)}
      </footer>
    </div>
  </dialog>;
}
