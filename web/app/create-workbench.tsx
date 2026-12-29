"use client";

import { useRef, useState, type FormEvent } from "react";
import type { WorkbenchEnvironment, WorkbenchRole } from "@/lib/contracts";

export default function CreateWorkbench({ environment, onCreated }: {
  environment: WorkbenchEnvironment;
  onCreated: (id: string) => void | Promise<void>;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [pending, setPending] = useState(false);
  const [created, setCreated] = useState("");
  const [error, setError] = useState("");
  const zone = environment === "dev" ? "开发服" : "常驻服";

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (pending) return;
    const form = event.currentTarget;
    const fields = new FormData(form);
    setPending(true);
    setCreated("");
    setError("");
    try {
      const response = await fetch("/api/workbenches", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          environment, name: fields.get("name"), username: fields.get("username"),
          password: fields.get("password") || undefined, characterId: Number(fields.get("characterId")),
        }),
      });
      const result = await response.json() as { ok: true; workbench: WorkbenchRole } | { ok: false; error: { message: string } };
      if (!result.ok) {
        setError(result.error.message);
        return;
      }
      if (!form.isConnected) return;
      form.reset();
      setCreated(result.workbench.id);
      try {
        await onCreated(result.workbench.id);
      } catch {
        setError("列表未能更新，请手动刷新列表，不要重复创建。");
      }
    } catch {
      setError("未能确认创建结果，请先刷新工作台列表。");
    } finally {
      setPending(false);
    }
  }

  return (
    <>
      <button className="create-workbench" disabled={pending} onClick={() => dialog.current?.showModal()}>
        <span aria-hidden="true">＋</span> 创建工作台
      </button>
      <dialog ref={dialog} className="workbench-dialog" aria-labelledby="create-title"
        onCancel={event => { if (pending) event.preventDefault(); }}
        onClose={event => {
          event.currentTarget.querySelector("form")?.reset();
          setError("");
          setCreated("");
        }}>
        <form method="post" autoComplete="off" onSubmit={submit}>
          <header><h2 id="create-title">创建工作台</h2><span className="pill">{zone}</span></header>
          {created ? <p role="status">已创建 {created}，客户端未启动。请在启动前核对并保存托管设置。</p> : <>
            <p>仅绑定{zone}已获授权的账号和角色，不注册账号、不建角，也不启动客户端。默认开启装备买卖和点券消费等托管，指导书兑换和消耗栏扩容默认关闭。</p>
            <div className="binding-fields">
              <label className="field-label">工作台名称
                <input name="name" required maxLength={255} pattern="[A-Za-z0-9][A-Za-z0-9_.\-]*"
                  title="以英文字母或数字开头，可含点、下划线和短横线" placeholder="例如 warrior-1" disabled={pending} />
              </label>
              <label className="field-label">游戏账号<input name="username" required disabled={pending} /></label>
              <label className="field-label">游戏密码（可选）
                <input name="password" type="password" autoComplete="off" placeholder="留空使用默认密码" disabled={pending} />
              </label>
              <label className="field-label">角色 ID（CID）
                <input name="characterId" type="number" required min={1} max={2147483647} disabled={pending} />
              </label>
            </div>
          </>}
          {error && <div className="error-banner" role="alert">{error}</div>}
          <footer>
            <button type="button" disabled={pending} onClick={() => dialog.current?.close()}>{created ? "完成" : "取消"}</button>
            {!created && <button className="primary" type="submit" disabled={pending}>{pending ? "创建中…" : `创建${zone}工作台`}</button>}
          </footer>
        </form>
      </dialog>
    </>
  );
}
