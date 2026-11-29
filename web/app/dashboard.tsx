"use client";

import { FormEvent, MouseEvent, useCallback, useEffect, useMemo, useState } from "react";

type Environment = "live" | "dev";

type Role = {
  environment: Environment;
  name: string;
  id: string;
};

type Job = {
  id: string;
  role: string;
  label: string;
  status: "queued" | "running" | "succeeded" | "failed";
  output: string;
  exitCode: number | null;
  createdAt: string;
  startedAt: string | null;
  finishedAt: string | null;
};

type Session = {
  configured: boolean;
  authenticated: boolean;
};

function message(error: unknown): string {
  return error instanceof Error ? error.message : "请求失败。";
}

async function jsonRequest<T>(url: string, init?: RequestInit): Promise<T> {
  const response = await fetch(url, { cache: "no-store", ...init });
  const body = (await response.json()) as { ok?: boolean; error?: { message?: string } } & T;
  if (!response.ok || body.ok === false) throw new Error(body.error?.message || `请求失败（${response.status}）`);
  return body;
}

async function loadStatus(role: Role): Promise<unknown> {
  try {
    return await jsonRequest(`/api/workbenches/${role.environment}/${encodeURIComponent(role.name)}/status`);
  } catch (requestError) {
    return { ok: false, error: message(requestError) };
  }
}

async function loadLogs(role: Role, source: "container" | "bot"): Promise<string> {
  const response = await fetch(
    `/api/workbenches/${role.environment}/${encodeURIComponent(role.name)}/logs?source=${source}&lines=300`,
    { cache: "no-store" },
  );
  const body = await response.text();
  if (!response.ok) {
    const parsed = JSON.parse(body) as { error?: { message?: string } };
    throw new Error(parsed.error?.message || "日志读取失败。");
  }
  return body || "（暂无日志）";
}

function statusText(status: unknown): string {
  if (typeof status !== "object" || status === null) return "未知";
  const root = status as Record<string, unknown>;
  const payload = typeof root.payload === "object" && root.payload !== null ? (root.payload as Record<string, unknown>) : root;
  const data = typeof payload.data === "object" && payload.data !== null ? (payload.data as Record<string, unknown>) : null;
  if (data && typeof data.status === "string") return data.status;
  if (data && typeof data.running === "boolean") return data.running ? "运行中" : "已停止";
  if (data && typeof data.stage === "string") return data.stage;
  return payload.ok === true ? "正常" : "未知";
}

export default function Dashboard() {
  const [session, setSession] = useState<Session | null>(null);
  const [token, setToken] = useState("");
  const [roles, setRoles] = useState<Role[]>([]);
  const [environment, setEnvironment] = useState<Environment>("dev");
  const [selectedId, setSelectedId] = useState("");
  const [status, setStatus] = useState<unknown>(null);
  const [ref, setRef] = useState("main");
  const [commandLine, setCommandLine] = useState("snapshot");
  const [followTarget, setFollowTarget] = useState("");
  const [logs, setLogs] = useState("");
  const [logSource, setLogSource] = useState<"container" | "bot">("container");
  const [job, setJob] = useState<Job | null>(null);
  const [error, setError] = useState("");
  const [monitoring, setMonitoring] = useState(false);
  const [controlEnabled, setControlEnabled] = useState(false);
  const [doubleClick, setDoubleClick] = useState(false);
  const [frame, setFrame] = useState(0);
  const [monitorError, setMonitorError] = useState("");

  const selected = useMemo(() => roles.find((item) => item.id === selectedId) ?? null, [roles, selectedId]);
  const visibleRoles = useMemo(() => roles.filter((item) => item.environment === environment), [roles, environment]);
  const busy = job?.status === "queued" || job?.status === "running";

  const refreshSession = useCallback(async () => {
    setSession(await jsonRequest<{ ok: true } & Session>("/api/session"));
  }, []);

  const refreshRoles = useCallback(async () => {
    const response = await jsonRequest<{ ok: true; workbenches: Role[] }>("/api/workbenches");
    const next = response.workbenches.find((item) => item.id === selectedId) ??
      response.workbenches.find((item) => item.environment === "dev") ?? response.workbenches[0] ?? null;
    setError("");
    setRoles(response.workbenches);
    setSelectedId(next?.id ?? "");
    setEnvironment(next?.environment ?? "dev");
  }, [selectedId]);

  const refreshStatus = useCallback(async () => {
    if (selected) setStatus(await loadStatus(selected));
  }, [selected]);

  const refreshLogs = useCallback(async () => {
    if (!selected) return;
    try {
      setLogs(await loadLogs(selected, logSource));
    } catch (requestError) {
      setLogs(`日志读取失败：${message(requestError)}`);
    }
  }, [logSource, selected]);

  useEffect(() => {
    let active = true;
    void jsonRequest<{ ok: true } & Session>("/api/session")
      .then((response) => {
        if (active) setSession(response);
      })
      .catch((requestError) => {
        if (active) setError(message(requestError));
      });
    return () => {
      active = false;
    };
  }, []);

  useEffect(() => {
    if (!session?.authenticated) return;
    let active = true;
    void jsonRequest<{ ok: true; workbenches: Role[] }>("/api/workbenches")
      .then((response) => {
        if (!active) return;
        const next = response.workbenches.find((item) => item.environment === "dev") ?? response.workbenches[0] ?? null;
        setError("");
        setRoles(response.workbenches);
        setSelectedId(next?.id ?? "");
        setEnvironment(next?.environment ?? "dev");
      })
      .catch((requestError) => {
        if (active) setError(message(requestError));
      });
    return () => {
      active = false;
    };
  }, [session?.authenticated]);

  useEffect(() => {
    if (!selected) return;
    let active = true;
    void loadStatus(selected).then((nextStatus) => {
      if (active) setStatus(nextStatus);
    });
    void loadLogs(selected, logSource)
      .then((nextLogs) => {
        if (active) setLogs(nextLogs);
      })
      .catch((requestError) => {
        if (active) setLogs(`日志读取失败：${message(requestError)}`);
      });
    return () => {
      active = false;
    };
  }, [logSource, selected]);

  useEffect(() => {
    if (!monitoring || !selected) return;
    const timer = window.setInterval(() => setFrame(Date.now()), 2000);
    return () => window.clearInterval(timer);
  }, [monitoring, selected]);

  useEffect(() => {
    if (!job || (job.status !== "queued" && job.status !== "running")) return;
    const timer = window.setInterval(() => {
      void jsonRequest<{ ok: true; job: Job }>(`/api/jobs/${job.id}`)
        .then((response) => {
          setJob(response.job);
          if (response.job.status === "succeeded" || response.job.status === "failed") {
            void refreshStatus();
            void refreshLogs();
          }
        })
        .catch((requestError) => setError(message(requestError)));
    }, 1000);
    return () => window.clearInterval(timer);
  }, [job, refreshLogs, refreshStatus]);

  async function authenticate(event: FormEvent) {
    event.preventDefault();
    setError("");
    try {
      await jsonRequest("/api/session", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token }),
      });
      setToken("");
      await refreshSession();
    } catch (requestError) {
      setError(message(requestError));
    }
  }

  async function logout() {
    await jsonRequest("/api/session", { method: "DELETE" });
    setSession({ configured: true, authenticated: false });
    setRoles([]);
    setSelectedId("");
  }

  async function submitAction(body: Record<string, unknown>) {
    if (!selected || busy) return;
    setError("");
    try {
      const response = await jsonRequest<{ ok: true; job: Job }>(
        `/api/workbenches/${selected.environment}/${encodeURIComponent(selected.name)}/actions`,
        {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body),
        },
      );
      setJob(response.job);
    } catch (requestError) {
      setError(message(requestError));
    }
  }

  function selectRole(id: string) {
    setSelectedId(id);
    const role = roles.find((item) => item.id === id);
    if (role) setEnvironment(role.environment);
    setControlEnabled(false);
    setMonitoring(false);
    setMonitorError("");
    setFrame(0);
  }

  async function loadEnvironment(next: Environment) {
    setEnvironment(next);
    const first = roles.find((item) => item.environment === next);
    selectRole(first?.id ?? "");
  }

  function handlePreviewClick(event: MouseEvent<HTMLImageElement>) {
    if (!controlEnabled || !selected || busy) return;
    const bounds = event.currentTarget.getBoundingClientRect();
    const x = Math.max(0, Math.min(1919, Math.floor(((event.clientX - bounds.left) / bounds.width) * 1920)));
    const y = Math.max(0, Math.min(1079, Math.floor(((event.clientY - bounds.top) / bounds.height) * 1080)));
    void submitAction({ action: "click", x, y, double: doubleClick });
  }

  if (!session) {
    return <main className="centered"><div className="login-card">正在连接工作台控制服务…</div></main>;
  }

  if (!session.authenticated) {
    return (
      <main className="centered">
        <form className="login-card" onSubmit={authenticate}>
          <div className="brand-mark">北斗</div>
          <p className="eyebrow">WORKBENCH CONTROL</p>
          <h1>工作台控制台</h1>
          <p className="muted">
            {session.configured ? "输入 BEIDOU_WEB_TOKEN 以继续。" : "服务端尚未配置至少 16 字符的 BEIDOU_WEB_TOKEN。"}
          </p>
          <label>
            控制台令牌
            <input type="password" value={token} onChange={(event) => setToken(event.target.value)} autoComplete="current-password" />
          </label>
          <button className="primary" type="submit" disabled={!session.configured}>进入控制台</button>
          {error && <p className="error-banner">{error}</p>}
        </form>
      </main>
    );
  }

  return (
    <main className="shell">
      <aside className="sidebar">
        <div className="brand">
          <div className="brand-mark small">北斗</div>
          <div><strong>工作台</strong><span>Control Station</span></div>
        </div>
        <div className="environment-switch">
          <button className={environment === "dev" ? "active" : ""} onClick={() => void loadEnvironment("dev")}>开发服</button>
          <button className={environment === "live" ? "active" : ""} onClick={() => void loadEnvironment("live")}>常驻服</button>
        </div>
        <nav className="role-list">
          {visibleRoles.map((role) => (
            <button key={role.id} className={role.id === selectedId ? "role active" : "role"} onClick={() => selectRole(role.id)}>
              <span className="status-dot" />
              <span><strong>{role.name}</strong><small>{role.environment.toUpperCase()}</small></span>
            </button>
          ))}
          {!visibleRoles.length && <p className="empty">该分区没有可见工作台。</p>}
        </nav>
        <button className="ghost bottom" onClick={() => void refreshRoles()}>刷新列表</button>
        <button className="ghost" onClick={() => void logout()}>退出登录</button>
      </aside>

      <section className="workspace">
        <header className="topbar">
          <div>
            <p className="eyebrow">{selected?.environment ?? "NO"} WORKBENCH</p>
            <h1>{selected?.name ?? "请选择工作台"}</h1>
          </div>
          <div className="top-actions">
            <span className={`pill ${statusText(status) === "running" || statusText(status) === "运行中" ? "online" : ""}`}>{statusText(status)}</span>
            <button className="ghost" onClick={() => void refreshStatus()} disabled={!selected}>刷新状态</button>
          </div>
        </header>

        {error && <div className="error-banner dismissible">{error}<button onClick={() => setError("")}>×</button></div>}

        <div className="dashboard-grid">
          <section className="panel lifecycle-panel">
            <div className="panel-heading"><div><p className="eyebrow">LIFECYCLE</p><h2>实例与版本</h2></div><span className="panel-index">01</span></div>
            <label className="field-label">分支、标签或提交</label>
            <div className="ref-row">
              <input value={ref} onChange={(event) => setRef(event.target.value)} placeholder="main" />
              <button className="primary" disabled={!selected || busy} onClick={() => void submitAction({ action: "rebuild", ref })}>重新构建</button>
            </div>
            <div className="action-grid">
              <button disabled={!selected || busy} onClick={() => void submitAction({ action: "open", ref })}>启动</button>
              <button disabled={!selected || busy} onClick={() => void submitAction({ action: "build", ref })}>仅构建</button>
              <button className="danger" disabled={!selected || busy} onClick={() => void submitAction({ action: "close" })}>退出客户端</button>
            </div>
            <p className="hint">重建会先准备并核验目标镜像；准备成功后才关闭旧实例。ref 不会写回角色的私密配置。</p>
            <details>
              <summary>原始状态</summary>
              <pre>{JSON.stringify(status, null, 2)}</pre>
            </details>
          </section>

          <section className="panel command-panel">
            <div className="panel-heading"><div><p className="eyebrow">BOT MAILBOX</p><h2>快捷指令</h2></div><span className="panel-index">02</span></div>
            <div className="shortcut-grid">
              {(["status", "hunt", "stay", "stop"] as const).map((kind) => (
                <button key={kind} disabled={!selected || busy} onClick={() => void submitAction({ action: "bot", kind, ttl: 10 })}>
                  {kind === "status" ? "状态" : kind === "hunt" ? "打猎" : kind === "stay" ? "原地等待" : "停止"}
                </button>
              ))}
            </div>
            <label className="field-label">跟随目标</label>
            <div className="ref-row">
              <input value={followTarget} onChange={(event) => setFollowTarget(event.target.value)} placeholder="角色名" />
              <button disabled={!followTarget.trim() || !selected || busy} onClick={() => void submitAction({ action: "bot", kind: "follow", target: followTarget, ttl: 10 })}>跟随</button>
            </div>
            <p className="hint">这里发送机器人文件邮箱指令，不伪装成游戏聊天。#过来等依赖聊天发送者的命令不在此入口中。</p>
          </section>

          <section className="panel terminal-panel wide">
            <div className="panel-heading"><div><p className="eyebrow">CLI / OPERATIONS</p><h2>命令与作业输出</h2></div><span className="panel-index">03</span></div>
            <form className="terminal-form" onSubmit={(event) => { event.preventDefault(); void submitAction({ action: "cli", commandLine }); }}>
              <span>$ workbench {selected?.id ?? "ROLE"}</span>
              <input value={commandLine} onChange={(event) => setCommandLine(event.target.value)} spellCheck={false} />
              <button className="primary" disabled={!selected || busy}>发送</button>
            </form>
            <div className="terminal-output">
              <div className="terminal-meta">
                <span>{job ? `${job.label} · ${job.status}` : "尚无 Web 作业"}</span>
                {job?.exitCode !== null && job?.exitCode !== undefined && <span>exit {job.exitCode}</span>}
              </div>
              <pre>{job?.output || "命令将以参数数组执行，不经过 shell。构建、启动和重建会在这里持续输出进度。"}</pre>
            </div>
          </section>

          <section className="panel monitor-panel wide">
            <div className="panel-heading"><div><p className="eyebrow">DISPLAY :97</p><h2>客户端画面</h2></div><span className="panel-index">04</span></div>
            <div className="monitor-toolbar">
              <label className="toggle"><input type="checkbox" checked={monitoring} onChange={(event) => { setMonitoring(event.target.checked); if (event.target.checked) setFrame(Date.now()); }} /><span />画面轮询</label>
              <label className="toggle"><input type="checkbox" checked={controlEnabled} onChange={(event) => setControlEnabled(event.target.checked)} /><span />允许单次点击</label>
              <label className="toggle"><input type="checkbox" checked={doubleClick} onChange={(event) => setDoubleClick(event.target.checked)} /><span />双击</label>
              <button className="ghost" onClick={() => setFrame(Date.now())} disabled={!selected}>抓取一帧</button>
            </div>
            <div className={`monitor ${controlEnabled ? "interactive" : ""}`}>
              {selected && (monitoring || frame) ? (
                // eslint-disable-next-line @next/next/no-img-element
                <img
                  key={`${selected.id}-${frame}`}
                  src={`/api/workbenches/${selected.environment}/${encodeURIComponent(selected.name)}/preview?t=${frame}`}
                  alt={`${selected.id} 当前 Xvfb 桌面`}
                  onClick={handlePreviewClick}
                  onLoad={() => setMonitorError("")}
                  onError={() => setMonitorError("当前实例没有可读取的画面。")}
                  draggable={false}
                />
              ) : <div className="monitor-placeholder">开启画面轮询后显示客户端桌面</div>}
              {monitorError && <div className="monitor-error">{monitorError}</div>}
            </div>
            <p className="hint warning">第一版仅提供只读画面与经现有 CLI 输入锁保护的单次坐标点击，不开放原始键盘、长按、剪贴板或裸 VNC。</p>
          </section>

          <section className="panel logs-panel wide">
            <div className="panel-heading"><div><p className="eyebrow">RUNTIME LOGS</p><h2>运行日志</h2></div><span className="panel-index">05</span></div>
            <div className="logs-toolbar">
              <div className="segmented">
                <button className={logSource === "container" ? "active" : ""} onClick={() => setLogSource("container")}>容器</button>
                <button className={logSource === "bot" ? "active" : ""} onClick={() => setLogSource("bot")}>机器人事件</button>
              </div>
              <button className="ghost" onClick={() => void refreshLogs()} disabled={!selected}>刷新日志</button>
            </div>
            <pre className="logs">{logs || "选择工作台后读取日志。"}</pre>
          </section>
        </div>
      </section>
    </main>
  );
}
