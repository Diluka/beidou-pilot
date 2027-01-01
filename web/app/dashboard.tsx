"use client";

import { FormEvent, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { botCommandAvailability, controllerStatus, type BotReadiness } from "@/lib/bot-readiness";
import { idleNotice, type IdleFeedback } from "@/lib/idle-feedback";
import { preferredWorkbench, type WorkbenchEnvironment } from "@/lib/workbench-selection";
import { currentGoal, isBotControl, parsedMoveTargets, quickActionAvailability, sameQuickRun, type MoveTargets, type QuickContext } from "@/lib/quick-actions";
import type { JobSnapshot as Job } from "@/lib/jobs";
import type { OperationJob } from "@/lib/operations";
import type { BotActivity } from "@/lib/workbenches";
import JobPanel from "./job-panel";
import CombatForm from "./combat-form";
import CatalogPanel from "./catalog-panel";
import GoalPanel from "./goal-panel";
import CreateWorkbench from "./create-workbench";
import WorkbenchMaintenance from "./workbench-maintenance";
import ManagementPanel from "./management-panel";
import FleetPanel from "./fleet-panel";
import HuntForm from "./hunt-form";
import GachaForm from "./gacha-form";
import DestinationForm from "./destination-form";
import MoveForm from "./move-form";
import PartyPanel from "./party-panel";
import QuestList from "./quest-list";
import RemoteConsole from "./remote-console";
import RuntimeLogs from "./runtime-logs";

type Environment = WorkbenchEnvironment;

type QuickTab = "move" | "combat" | "hunt" | "supply" | "gacha" | "revive" | "quests" | "party" | "bot";

const QUICK_TABS: { id: QuickTab; label: string }[] = [
  { id: "move", label: "移动" },
  { id: "combat", label: "战斗" },
  { id: "hunt", label: "狩猎" },
  { id: "supply", label: "补给" },
  { id: "gacha", label: "抽奖" },
  { id: "revive", label: "复活" },
  { id: "quests", label: "任务" },
  { id: "party", label: "队伍" },
  { id: "bot", label: "机器人" },
];

type Role = {
  environment: Environment;
  name: string;
  id: string;
  status: "running" | "stopped" | "error";
  running: boolean;
  containerId: string | null;
  dockerState: string | null;
  error: string | null;
};

type RoleDisplayStatus = Role["status"] | "loading";

type Session = {
  configured: boolean;
  authenticated: boolean;
};

type LoadedStatus = {
  value: unknown;
  bot: BotReadiness;
  activity?: BotActivity | null;
  quick: QuickContext | null;
  targets: MoveTargets | null;
};

function moveTargets(value: unknown): MoveTargets | null {
  // /status 已把 targets.json 解析成 camelCase 结构，这里只校验形状，不能二次解析。
  return parsedMoveTargets(value);
}

type SelectedStatus = LoadedStatus & {
  roleId: string;
  containerId: string | null;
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

async function loadStatus(role: Pick<Role, "environment" | "name">, mode: "panel" | "preflight" = "panel"): Promise<LoadedStatus> {
  try {
    const url = `/api/workbenches/${role.environment}/${encodeURIComponent(role.name)}/status`;
    const response = await fetch(mode === "panel" ? `${url}?activity=1` : url, { cache: "no-store" });
    const body = (await response.json()) as {
      bot?: BotReadiness;
      activity?: BotActivity | null;
      quick?: QuickContext | null;
      targets?: unknown;
      error?: { message?: string };
    };
    const quick = response.ok ? body.quick ?? null : null;
    const targets = moveTargets(body.targets);
    if (
      body.bot &&
      (body.bot.ready === true || body.bot.ready === false || body.bot.ready === null) &&
      (body.bot.reason === null || typeof body.bot.reason === "string")
    ) {
      return { value: body, bot: body.bot, quick, targets, activity: response.ok ? body.activity : null };
    }
    return {
      value: body,
      quick, targets,
      bot: {
        ready: null,
        reason: response.ok ? "状态响应缺少有效的机器人就绪结果。" : body.error?.message || `状态刷新失败（${response.status}）。`,
      },
    };
  } catch (requestError) {
    const reason = message(requestError);
    return { value: { ok: false, error: reason }, quick: null, targets: null,
      bot: { ready: null, reason: `状态刷新失败：${reason}` } };
  }
}

function statusText(status: unknown, stale: boolean): string {
  if (typeof status !== "object" || status === null) return "未知";
  const root = status as Record<string, unknown>;
  const payload = typeof root.payload === "object" && root.payload !== null ? (root.payload as Record<string, unknown>) : root;
  const data = typeof payload.data === "object" && payload.data !== null ? (payload.data as Record<string, unknown>) : null;
  if (data?.running === true && stale) return "运行中 · 原生采样过期";
  if (data?.running === true && data.stage === "STARTING") return "运行中 · 等待原生采样";
  if (data && typeof data.status === "string") return data.status;
  if (data && typeof data.running === "boolean") return data.running ? "运行中" : "已停止";
  if (data && typeof data.stage === "string") return data.stage;
  return payload.ok === true ? "正常" : "未知";
}

function roleStatusText(status: RoleDisplayStatus): string {
  if (status === "running") return "运行";
  if (status === "stopped") return "停止";
  if (status === "loading") return "加载";
  return "错误";
}

function jobStatusPresentation(job: Job): { title: string; icon: string } {
  const operation = /^(构建|重启|启动|退出|补给|抽奖|复活|前往|待命|战斗|狩猎|邀请|退队|解散队伍)(?:\s|$)/.exec(job.label)?.[1] ?? "作业";
  if (job.status === "queued") return { title: `${operation}等待中`, icon: "…" };
  if (job.status === "deferred") return { title: "指令已排队，尚未确认执行", icon: "…" };
  if (job.action === "hunt" && job.status === "running") return { title: "等待狩猎受理回执", icon: "↻" };
  if (job.status === "accepted") return { title: job.action === "hunt" ? "狩猎请求已受理" : "机器人指令已受理", icon: "→" };
  if (job.status === "unknown") return { title: "结果未知", icon: "?" };
  if (job.status === "superseded") return { title: "已被新指令替代", icon: "→" };
  if (job.status === "running" && job.action === "combat") return { title: "等待战斗结果", icon: "↻" };
  if (job.status === "running") return { title: `${operation}进行中`, icon: "↻" };
  if (job.status === "cancelled") return { title: `${job.action === "move" ? "移动" : operation}已停止`, icon: "■" };
  if (job.status === "partial") return { title: job.action === "gacha" ? "抽奖提前停止" : "补给部分完成", icon: "!" };
  if (job.status === "succeeded" && job.action === "party-invite") return { title: "邀请已发出", icon: "→" };
  if (job.status === "succeeded") return { title: `${operation}成功`, icon: "✓" };
  return { title: `${operation}失败`, icon: "!" };
}

export default function Dashboard() {
  const [session, setSession] = useState<Session | null>(null);
  const [token, setToken] = useState("");
  const [roles, setRoles] = useState<Role[]>([]);
  const [maintaining, setMaintaining] = useState<Role | null>(null);
  const [catalogOpen, setCatalogOpen] = useState(false);
  const [repairCount, setRepairCount] = useState(0);
  const rolesRequest = useRef<Promise<void> | null>(null);
  const [environment, setEnvironment] = useState<Environment>("live");
  const environmentRef = useRef<Environment>("live");
  const [selectedId, setSelectedId] = useState("");
  const selectedIdRef = useRef("");
  const [status, setStatus] = useState<SelectedStatus | null>(null);
  const [ref, setRef] = useState("main");
  const [checkVersion, setCheckVersion] = useState(true);
  const [skipCi, setSkipCi] = useState(false);
  const [commandLine, setCommandLine] = useState("snapshot");
  const [jobs, setJobs] = useState<Record<string, Job>>({});
  const [sharedJob, setSharedJob] = useState<Pick<Job, "role" | "action"> | null>(null);
  const [sharedGacha, setSharedGacha] = useState<OperationJob | null>(null);
  const sharedBusyRole = sharedJob?.role;
  const [huntRuns, setHuntRuns] = useState<Record<string, QuickContext & { previousId?: string }>>({});
  const submittingRoles = useRef(new Set<string>());
  const [pendingActions, setPendingActions] = useState<Record<string, "submitting" | "stopping" | null>>({});
  const [idleFeedback, setIdleFeedback] = useState<Record<string, IdleFeedback | undefined>>({});
  const [quickTab, setQuickTab] = useState<QuickTab>("move");
  const [moveChoice, setMoveMode] = useState<"destination" | "reference" | null>(null);
  const [followTarget, setFollowTarget] = useState("");
  const [error, setError] = useState("");

  const selected = useMemo(() => roles.find((item) => item.id === selectedId) ?? null, [roles, selectedId]);
  const lifecycleAction = selected?.running ? "rebuild" : "open";
  const selectedEnvironment = selected?.environment ?? null;
  const selectedName = selected?.name ?? null;
  const selectedContainerId = selected?.containerId ?? null;
  const visibleRoles = useMemo(() => roles.filter((item) => item.environment === environment), [roles, environment]);
  const job = selectedId ? jobs[selectedId] ?? null : null;
  const activeJobKey = Object.values(jobs)
    .filter((candidate) => candidate.status === "queued" || candidate.status === "running" || candidate.status === "deferred")
    // 轮询只依赖活跃作业的身份，不能因更新输出而提前重新触发。
    .map((candidate) => `${candidate.role}:${candidate.id}:${candidate.action}`)
    .sort()
    .join(",");
  const pendingAction = pendingActions[selectedId];
  const selectedStatus = status?.roleId === selectedId && status.containerId === selectedContainerId ? status : null;
  const sampleStale = selectedStatus?.bot.reason === "stale_bridge_state";
  const activity = selectedStatus?.activity;
  const selectedStatusText = statusText(selectedStatus?.value, sampleStale);
  const moveMode = moveChoice ?? (selectedStatus?.targets ? "reference" : "destination");
  const quick = selected?.running ? selectedStatus?.quick ?? null : null;
  const idle = idleNotice(idleFeedback[selectedId], selectedId, quick, job, selectedStatus?.bot.ready ?? null);
  const submitted = huntRuns[selectedId];
  const currentHuntRun = submitted && quick && submitted.instanceId === quick.instanceId &&
    submitted.characterId === quick.characterId && submitted.mapId === quick.mapId ? submitted.runId : undefined;
  const goal = currentGoal(quick, selectedStatus?.bot.ready ? selectedStatus.targets : null,
    currentHuntRun === quick?.runId ? job?.huntRequestId : undefined, submitted?.previousId);
  // 发令页需要刷新候选怪物；有活动目标时，所有标签页都保持相同的进度刷新频率。
  const trackingProgress = !!selected?.running && (quickTab === "hunt" || quickTab === "combat" ||
    (!!activity && activity.kind !== "idle") || (!!goal && goal.kind !== "last") ||
    (job?.status === "running" && (job.action === "combat" || job.action === "move")));
  const jobPresentation = job && (job.action !== "idle" || idle) &&
    (job.action !== "hunt" || job.status !== "accepted" || (quick && currentHuntRun === quick.runId)) ? jobStatusPresentation(job) : null;
  const endpoint = selected ? `/api/workbenches/${selected.environment}/${encodeURIComponent(selected.name)}` : "";
  const botAvailability = selected
    ? botCommandAvailability(selectedStatus?.bot ?? null)
    : { enabled: false, message: "选择工作台后查询机器人就绪状态。", warning: false };
  const availability = quickActionAvailability({
    quick,
    botReady: botAvailability.enabled,
    submitting: Boolean(pendingAction),
    activeAction: job?.status === "queued" || job?.status === "running" ? job.action :
      sharedBusyRole === selectedId ? sharedJob?.action : undefined,
  });
  const { busy } = availability;
  const drawing = (job?.action === "gacha" && (job.status === "queued" || job.status === "running")) ||
    (sharedBusyRole === selectedId && sharedJob?.action === "gacha");
  const previousDraw = sharedGacha?.role === selectedId && sharedGacha.runId === quick?.runId ? sharedGacha : null;
  const draw = job?.action === "gacha" && job.runId === quick?.runId && (!previousDraw || job.createdAt >= previousDraw.createdAt)
    ? job : previousDraw;

  const refreshSession = useCallback(async () => {
    setSession(await jsonRequest<{ ok: true } & Session>("/api/session"));
  }, []);

  const refreshRoles = useCallback((): Promise<void> => {
    if (rolesRequest.current) return rolesRequest.current;
    const request = jsonRequest<{ ok: true; workbenches: Role[] }>("/api/workbenches")
      .then((response) => {
        const next = preferredWorkbench(response.workbenches, selectedIdRef.current, environmentRef.current);
        selectedIdRef.current = next?.id ?? "";
        setError("");
        setRoles(response.workbenches);
        setSelectedId(selectedIdRef.current);
        setEnvironment(environmentRef.current);
      })
      .finally(() => {
        if (rolesRequest.current === request) rolesRequest.current = null;
      });
    rolesRequest.current = request;
    return request;
  }, []);

  const refreshStatus = useCallback(async () => {
    if (!selectedEnvironment || !selectedName || !selectedId) return;
    const roleId = selectedId;
    const nextStatus = await loadStatus({ environment: selectedEnvironment, name: selectedName });
    if (selectedIdRef.current !== roleId) return;
    setStatus({ roleId, containerId: selectedContainerId, ...nextStatus });
  }, [selectedContainerId, selectedEnvironment, selectedId, selectedName]);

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
    let timer: number | null = null;
    const poll = async () => {
      try {
        await refreshRoles();
      } catch (requestError) {
        if (active) setError(message(requestError));
      } finally {
        if (active) timer = window.setTimeout(() => void poll(), 7_000);
      }
    };
    void poll();
    return () => {
      active = false;
      if (timer !== null) window.clearTimeout(timer);
    };
  }, [refreshRoles, session?.authenticated]);

  useEffect(() => {
    if (!selectedEnvironment || !selectedName || !selectedId) return;
    const roleId = selectedId;
    const role = { environment: selectedEnvironment, name: selectedName };
    let active = true;
    let timer: number | null = null;
    const poll = async () => {
      const nextStatus = await loadStatus(role);
      if (!active) return;
      setStatus({ roleId, containerId: selectedContainerId, ...nextStatus });
      timer = window.setTimeout(() => void poll(), trackingProgress ? 1_500 : 7_000);
    };
    void poll();
    return () => {
      active = false;
      if (timer !== null) window.clearTimeout(timer);
    };
  }, [trackingProgress, selectedContainerId, selectedEnvironment, selectedId, selectedName]);

  useEffect(() => {
    if (!activeJobKey) return;
    const jobIds = activeJobKey.split(",").map((key) => key.split(":"));
    let active = true;
    let timer: number | null = null;
    const poll = async () => {
      await Promise.all(jobIds.map(([role, id, action]) => jsonRequest<{ ok: true; job: Job }>(`/api/jobs/${id}`)
        .then(async (response) => {
          if (!active) return;
          if (response.job.role !== role || response.job.id !== id || response.job.action !== action) {
            throw new Error("作业结果与当前请求不符。");
          }
          if (action === "idle") {
            setIdleFeedback((current) => {
              const attempt = current[role];
              return attempt?.kind === "poll" && attempt.jobId === id && attempt.error
                ? { ...current, [role]: { ...attempt, error: undefined } } : current;
            });
          }
          if (response.job.status !== "queued" && response.job.status !== "running" && response.job.status !== "deferred") {
            // 同步实例状态后再解除作业对启停按钮的禁用。
            await refreshRoles().catch((requestError) => { if (active) setError(message(requestError)); });
            if (!active) return;
            if (response.job.role === selectedIdRef.current) void refreshStatus();
          }
          setJobs((current) => current[response.job.role]?.id === response.job.id
            ? { ...current, [response.job.role]: { ...current[response.job.role], ...response.job } }
            : current);
        })
        .catch((requestError) => {
          if (!active) return;
          if (action === "idle") {
            setIdleFeedback((current) => {
              const attempt = current[role];
              return attempt?.kind === "poll" && attempt.jobId === id
                ? { ...current, [role]: { ...attempt, error: message(requestError) } } : current;
            });
          } else if (role === selectedIdRef.current) setError(message(requestError));
        })));
      if (active) timer = window.setTimeout(() => void poll(), 1000);
    };
    void poll();
    return () => {
      active = false;
      if (timer !== null) window.clearTimeout(timer);
    };
  }, [activeJobKey, refreshRoles, refreshStatus]);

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
    selectedIdRef.current = "";
    setSession({ configured: true, authenticated: false });
    setCatalogOpen(false);
    setRoles([]);
    setSelectedId("");
    setStatus(null);
    setJobs({});
    setSharedJob(null);
    setSharedGacha(null);
    setHuntRuns({});
    setIdleFeedback({});
    setCheckVersion(true);
    setSkipCi(false);
    environmentRef.current = "live";
    setEnvironment("live");
  }

  async function submitAction(body: Record<string, unknown>) {
    const stopping = body.action === "idle";
    const allowed = stopping ? availability.idle : isBotControl(body.action) ? availability.botCommands : !busy;
    if (!selected || !allowed) return;
    const roleId = selected.id;
    if (submittingRoles.current.has(roleId)) return;
    submittingRoles.current.add(roleId);
    setPendingActions((current) => ({ ...current, [roleId]: stopping ? "stopping" : "submitting" }));
    setError("");
    const scope = stopping && quick ? { role: roleId, quick } : null;
    setIdleFeedback((current) => ({ ...current, [roleId]: scope ? { ...scope, kind: "submitting" } : undefined }));
    try {
      const partyAction = body.action === "party-invite" || body.action === "party-leave" || body.action === "party-disband";
      const signup = body.action === "bot" && body.kind === "lpq";
      if (partyAction || signup || body.action === "supply" || body.action === "gacha" || body.action === "revive" || body.action === "bot-start") {
        // 轮询间隔内可能已重启或切换角色。保留页面选择时的上下文，不把它拼入操作请求。
        const fresh = await loadStatus(selected, "preflight");
        if (selectedIdRef.current !== roleId) return;
        // 预检不等待活动查询，也不拿缺少活动的结果覆盖正常面板。被拒绝时展示新的现场。
        const reject = (message: string) => {
          setStatus({ roleId, containerId: selected.containerId, ...fresh });
          setError(message);
        };
        if (!quick || !sameQuickRun(quick, fresh.quick) || fresh.bot.reason === "stale_bridge_state") {
          return reject("无法确认仍是同一次运行的角色，未提交操作。请核对刷新后的状态。");
        }
        const currentBot = botCommandAvailability(fresh.bot);
        if (currentBot.stopOnly || ((body.action === "supply" || signup) && !currentBot.enabled)) return reject(currentBot.message);
        if (body.action === "gacha" && (!fresh.bot.ready || fresh.quick?.mapUnavailable || !fresh.quick?.hp)) {
          return reject("请等待角色存活、入图且主控就绪后再抽奖。");
        }
        if ((partyAction || signup) && fresh.quick?.mapId !== quick.mapId) return reject("地图已变化，请重新选择队伍操作。");
        if (body.action === "revive" && fresh.quick?.hp !== 0) return reject("未确认角色仍处于死亡状态，未提交复活。");
      }
      const response = await jsonRequest<{ ok: true; job: Job; interrupt: boolean }>(`${endpoint}/actions`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(body),
      });
      if (scope) {
        if (response.job.role !== roleId || response.job.action !== "idle") throw new Error("停止回执与当前工作台不符。");
        const attempt: IdleFeedback = response.interrupt
          ? { ...scope, kind: "interrupt", result: response.job }
          : { ...scope, kind: "poll", jobId: response.job.id };
        setIdleFeedback((current) => ({ ...current, [roleId]: attempt }));
      }
      if (response.interrupt) {
        void refreshStatus();
      } else {
        if (body.action === "hunt" && quick) {
          const previousId = selectedStatus?.targets?.hunt?.requestId;
          setHuntRuns((current) => ({ ...current, [roleId]: { ...quick, previousId } }));
        }
        setJobs((current) => ({ ...current, [response.job.role]: response.job }));
      }
    } catch (requestError) {
      if (scope) {
        setIdleFeedback((current) => ({ ...current, [roleId]: { ...scope, kind: "error", message: message(requestError) } }));
      } else setError(message(requestError));
    } finally {
      submittingRoles.current.delete(roleId);
      setPendingActions((current) => ({ ...current, [roleId]: null }));
    }
  }

  function submitVersionAction() {
    setSkipCi(false);
    return submitAction({ action: lifecycleAction, ref, skipCi, reuseImage: !checkVersion });
  }

  function selectRole(id: string) {
    setCatalogOpen(false);
    selectedIdRef.current = id;
    setSkipCi(false);
    setStatus(null);
    setSelectedId(id);
    const role = roles.find((item) => item.id === id);
    if (role) {
      environmentRef.current = role.environment;
      setEnvironment(role.environment);
    }
  }

  function loadEnvironment(next: Environment) {
    environmentRef.current = next;
    setEnvironment(next);
    setSkipCi(false);
    const first = roles.find((item) => item.environment === next);
    selectedIdRef.current = first?.id ?? "";
    setStatus(null);
    setSelectedId(selectedIdRef.current);
  }

  if (!session) {
    return <main className="centered"><div className="login-card">正在连接工作台控制服务…</div></main>;
  }

  if (!session.authenticated) {
    return (
      <main className="centered">
        <form className="login-card" onSubmit={authenticate}>
          <div className="brand">
            <div className="brand-mark" aria-hidden="true">北斗</div>
            <h1>北斗工作台</h1>
          </div>
          {!session.configured && <p className="muted">服务端尚未配置至少 6 字符的 BEIDOU_WEB_TOKEN。</p>}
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
          <div className="brand-mark" aria-hidden="true">北斗</div>
          <strong>工作台</strong>
        </div>
        <div className="environment-switch">
          <button className={environment === "live" ? "active" : ""} onClick={() => void loadEnvironment("live")}>常驻服</button>
          <button className={environment === "dev" ? "active" : ""} onClick={() => void loadEnvironment("dev")}>开发服</button>
        </div>
        <div className="sidebar-actions">
          <button className="ghost" onClick={() => void refreshRoles().catch((requestError) => setError(message(requestError)))}>刷新列表</button>
          <button className="ghost" onClick={() => void logout()}>退出登录</button>
        </div>
        <nav className="role-list" aria-label="工作台列表">
          <CreateWorkbench key={`create:${environment}`} environment={environment} onCreated={async (id) => {
            await rolesRequest.current;
            if (environmentRef.current !== environment) return;
            selectRole(id);
            await refreshRoles();
          }} />
          {visibleRoles.map((role) => {
            const roleJob = jobs[role.id];
            const activeJob = roleJob?.status === "queued" || roleJob?.status === "running" || (role.id === selectedId && role.id === sharedBusyRole);
            const displayStatus: RoleDisplayStatus = activeJob ? "loading" : role.status;
            const detail = role.error ?? role.dockerState ?? roleStatusText(displayStatus);
            return (
              <div key={role.id} className={role.id === selectedId ? "role-row active" : "role-row"}>
                <button className="role" onClick={() => selectRole(role.id)} title={detail}
                  aria-current={role.id === selectedId ? "true" : undefined}>
                  <span className={`status-dot ${displayStatus}`} aria-hidden="true" />
                  <strong>{role.name}</strong>
                  <span className={`role-status ${displayStatus}`}>{roleStatusText(displayStatus)}</span>
                </button>
                <button className="role-more" aria-label={`管理工作台 ${role.id}`} aria-haspopup="dialog"
                  title="重建或删除工作台" onClick={() => setMaintaining(role)}>⋯</button>
              </div>
            );
          })}
          {!visibleRoles.length && <p className="empty">该分区没有可见工作台。</p>}
        </nav>
        {maintaining && <WorkbenchMaintenance role={maintaining}
          busy={Boolean(pendingActions[maintaining.id]) || ["running", "queued"].includes(jobs[maintaining.id]?.status) || maintaining.id === sharedBusyRole}
          onClose={() => setMaintaining(null)} onComplete={async (action) => {
            const id = maintaining.id;
            // 维护前发出的列表请求无论成败都已过期，等它结束再取最新列表。
            if (rolesRequest.current) await Promise.allSettled([rolesRequest.current]);
            if (action === "archive") {
              setRoles(current => current.filter(item => item.id !== id));
              setJobs(current => {
                const next = { ...current };
                delete next[id];
                return next;
              });
              if (selectedIdRef.current === id) selectRole("");
            } else if (selectedIdRef.current === id) {
              setRepairCount(count => count + 1);
              await refreshStatus();
            }
            await refreshRoles();
          }} />}
      </aside>

      <section className="workspace">
        <header className="topbar">
          <div className="workspace-title">
            <h1>{selected?.name ?? "请选择工作台"}</h1>
            {selected && <span className={`pill ${selectedStatusText === "running" || selectedStatusText === "运行中" ? "online" : ""}`}>客户端：{selectedStatusText}</span>}
            {selected?.running && <span className={`pill ${botAvailability.enabled ? "online" : ""}`}>
              {controllerStatus(selectedStatus?.bot ?? null)}
            </span>}
          </div>
          <div className="workspace-title">
            <button aria-expanded={catalogOpen} onClick={() => setCatalogOpen(!catalogOpen)}>角色档案</button>
            <a className="log-link" href={`/llm-logs/${environment}`} target="_blank" rel="noreferrer">LLM 日志 ↗</a>
            <a className="log-link" target="_blank" rel="noreferrer"
              href={`/hunts/${environment}${selected?.environment === environment ? `?role=${encodeURIComponent(selected.id)}` : ""}`}>
              狩猎分析 ↗
            </a>
            <button className="ghost" onClick={() => void refreshStatus()} disabled={!selected}>刷新状态</button>
          </div>
        </header>

        {error && <div className="error-banner dismissible">{error}<button onClick={() => setError("")}>×</button></div>}

        {catalogOpen && <CatalogPanel key={`catalog:${environment}`} environment={environment} roles={visibleRoles}
          onSelect={(id) => {
            if (id === selectedId) setCatalogOpen(false);
            else selectRole(id);
          }} />}

        {selected && selected.environment === environment && (
          <ManagementPanel key={`management:${selected.id}:${repairCount}`} endpoint={endpoint} running={selected.running}
            bot={selectedStatus?.bot} targets={selectedStatus?.targets} />
        )}
        <FleetPanel key={environment} environment={environment} roles={visibleRoles} selectedId={selectedId} />

        <div className="dashboard-grid">
          <div className="dashboard-column">
            <section className="panel lifecycle-panel">
              <div className="panel-heading"><h2>实例与版本</h2></div>
              <div className="version-field">
                <label className="field-label" htmlFor="source-ref">分支、标签或提交</label>
                <input id="source-ref" value={ref} onChange={(event) => { setRef(event.target.value); setSkipCi(false); }} placeholder="main" />
              </div>
              <div className="build-options">
                <label className="build-option">
                  <input type="checkbox" checked={checkVersion} disabled={!selected || busy}
                    onChange={(event) => setCheckVersion(event.target.checked)} aria-describedby="check-version-hint" />
                  重新构建
                </label>
                <label className="build-option">
                  <input type="checkbox" checked={skipCi} disabled={!selected || busy}
                    onChange={(event) => setSkipCi(event.target.checked)} aria-describedby="skip-ci-hint" />
                  本次不等待 CI
                </label>
              </div>
              <div className="action-grid">
                <button className="primary" disabled={!selected || busy} onClick={() => void submitVersionAction()}>
                  {lifecycleAction === "rebuild" ? "重启" : "启动"}
                </button>
                <button className="danger" disabled={!selected || busy} onClick={() => void submitAction({ action: "close" })}>退出客户端</button>
              </div>
              <div className="lifecycle-details">
                <details>
                  <summary>构建说明</summary>
                  <p className="hint" id="check-version-hint">勾选「重新构建」时按所选版本准备镜像；取消时优先复用现有镜像。</p>
                  <p className="hint" id="skip-ci-hint">不等待 CI 时，构建只使用兼容的本地 Windows 桥工件。</p>
                  <p className="hint">重启只在镜像准备成功后才关闭旧实例。</p>
                </details>
                <details>
                  <summary>原始状态</summary>
                  <pre>{JSON.stringify(selectedStatus?.value ?? null, null, 2)}</pre>
                </details>
              </div>
            </section>

            <section className="panel command-panel">
              <div className="panel-heading command-heading">
                <h2>快捷指令</h2>
                <div className="command-stop">
                  <button className="ghost" title="停止当前动作，不退出客户端" disabled={!availability.idle} onClick={() => void submitAction({ action: "idle" })}>停止</button>
                </div>
                {idle && <div className={`idle-feedback ${idle.tone}`} role="status" aria-live="polite" aria-atomic="true">
                  <p>{idle.message}</p>
                  {idle.recovery && !botAvailability.stopOnly && <p>入图后主控常驻，确认安全时会自动恢复。若持续未就绪，请用 <code>script status</code> 核对脚本占用和交接状态。仅在确认主控未运行且没有交接时，到「机器人」页点「启动主控」恢复。</p>}
                </div>}
              </div>
              {quick && !quick.mapUnavailable && !botAvailability.stopOnly && quickTab === "party" ? (
                <p className="hint">查看队伍无需托管。开启「组队与跟随」后可操作队伍，未组队时会自动接受邀请。</p>
              ) : (
                <p className={`hint ${botAvailability.warning ? "warning" : ""}`} role="status" aria-live="polite">
                  {botAvailability.message}
                </p>
              )}
              {selectedStatus?.bot.lpq && <p className="hint" role="status">时空裂缝 · 第 {selectedStatus.bot.lpq.level} 关</p>}
              {botAvailability.stopOnly ? null : quick ? (
                <div className="quick-targets" key={`${selectedId}/${quick.runId}/${quick.instanceId}/${quick.characterId}`}>
                  <div className="command-tabs" role="tablist" aria-label="快捷指令">
                    {QUICK_TABS.map(({ id, label }) => (
                      <button key={id} role="tab" aria-selected={quickTab === id}
                        className={quickTab === id ? "active" : ""} onClick={() => setQuickTab(id)}>{label}</button>
                    ))}
                  </div>
                  {pendingAction === "submitting" && <p className="hint" role="status">正在提交快捷操作…</p>}
                  <div className="command-tab-panel" role="tabpanel">
                    {quickTab === "move" && (
                      <>
                        <div className="segmented" role="group" aria-label="移动方式">
                          <button aria-pressed={moveMode === "destination"} onClick={() => setMoveMode("destination")}>目的地输入</button>
                          <button aria-pressed={moveMode === "reference"} disabled={quick.mapUnavailable} onClick={() => setMoveMode("reference")}>当前地图参照物</button>
                        </div>
                        {moveMode === "destination" ? (
                          <DestinationForm disabled={!availability.botCommands} mapOnly={quick.mapUnavailable}
                            run={(kind, target) => void submitAction({ action: "move", kind, target })} />
                        ) : (
                          <MoveForm disabled={!availability.move} targets={selectedStatus?.targets ?? null}
                            run={(kind, target, preference) => void submitAction({ action: "move", kind, target, ...preference })} />
                        )}
                        <p className="hint">
                          {moveMode === "destination"
                            ? "可前往指定地图或同图 NPC。搜索结果不代表可达，传送可能消耗金币。"
                            : "选择当前地图的 NPC、玩家、平台或传送门。默认只赶路。"}
                        </p>
                      </>
                    )}
                    {(quickTab === "combat" || quickTab === "hunt") && (sampleStale ? (
                      <p className="hint warning" role="status">原生采样过期，请等待更新后再发令。</p>
                    ) : (
                      <CombatForm disabled={!availability.combat} key={quick.mapId} quick={quick}
                        huntTab={quickTab === "hunt"} targets={selectedStatus?.targets ?? null}
                        run={(preference) => void submitAction({ action: "combat", ...preference })}
                        renderHunt={(selection, showHunt) => (
                          <HuntForm disabled={!availability.combat} botReady={selectedStatus?.bot.ready === true} quick={quick} selection={selection}
                            targets={selectedStatus?.targets ?? null} handoff={!!selectedStatus?.bot.canReceive && !quick.mapUnavailable}
                            run={(preference) => {
                              showHunt();
                              void submitAction({ action: "hunt", ...preference });
                            }} />
                        )} />
                    ))}
                    {quickTab === "supply" && (
                      <div className="tab-actions">
                        <button disabled={!availability.supply}
                          onClick={() => void submitAction({ action: "supply" })}>
                          {job?.action === "supply" && (job.status === "queued" || job.status === "running")
                            ? "等待补给结果…" : "开始补给"}
                        </button>
                        <p className="hint">补充药品、弹药和宠物食品，按托管设置清包。开启出售杂物会卖掉普通回城卷，不再补买。</p>
                      </div>
                    )}
                    {quickTab === "gacha" && (
                      <GachaForm running={drawing} result={draw}
                        disabledReason={quick.mapUnavailable ? "等待角色入图后再抽奖。" :
                          quick.hp === 0 ? "角色已死亡，请先复活。" : quick.hp === null ? "等待确认角色生命值。" :
                          !selectedStatus?.bot.ready ? "抽奖需要主控就绪，请等待交接完成。" :
                          pendingAction ? "正在提交指令。" : !availability.gacha ? "请等待当前工作台作业结束。" : undefined}
                        run={(count, pool) => void submitAction({ action: "gacha", count, pool })} />
                    )}
                    {quickTab === "revive" && (
                      <div className="tab-actions">
                        <button disabled={!availability.revive}
                          onClick={() => void submitAction({ action: "revive" })}>复活</button>
                        <p className="hint">仅在当前角色已确认死亡时可点。</p>
                      </div>
                    )}
                    {quickTab === "quests" && <QuestList endpoint={endpoint} disabled={!availability.quests} />}
                    {quickTab === "party" && !quick.mapUnavailable && (
                      <>
                        <PartyPanel key={`${quick.mapId}/${busy}`} endpoint={endpoint} quick={quick}
                          disabled={busy} run={(action) => void submitAction(action)} />
                        <div className="tab-actions">
                          <button disabled={!availability.botCommands || quick.mapId !== 221024500}
                            onClick={() => void submitAction({ action: "bot", kind: "lpq" })}>报名时空裂缝</button>
                          <p className="hint">队长在报名大厅（221024500）发起。每个托管角色需开启时空裂缝、组队、协同、聊天、跨图、狩猎与领奖。</p>
                        </div>
                      </>
                    )}
                    {quickTab === "bot" && (
                      <div className="tab-actions">
                        <div className="shortcut-actions">
                          <button disabled={busy || selectedStatus?.bot.reason !== "script_not_running"}
                            onClick={() => void submitAction({ action: "bot-start" })}>启动主控</button>
                          <button disabled={!availability.botCommands}
                            onClick={() => void submitAction({ action: "bot", kind: "status" })}>状态</button>
                        </div>
                        <div className="ref-row">
                          <input aria-label="跟随目标" value={followTarget} onChange={(event) => setFollowTarget(event.target.value)}
                            placeholder="输入跟随角色名" />
                          <button disabled={!followTarget.trim() || !availability.botCommands}
                            onClick={() => void submitAction({ action: "bot", kind: "follow", target: followTarget })}>跟随</button>
                        </div>
                        <p className="hint">按角色名指定跟随目标。全图狩猎可在「狩猎」页设置。</p>
                      </div>
                    )}
                  </div>
                </div>
              ) : sampleStale ? (
                <p className="hint warning" role="status">当前角色尚未重新确认，暂时无法发送快捷指令。采样恢复后会自动更新。</p>
              ) : <p className="hint">入图并确认当前角色后，可移动、战斗、组队或执行其它快捷指令。</p>}
            </section>

            {selected && <JobPanel key={`jobs:${selectedId}`} role={selectedId} endpoint={endpoint}
              request={jsonRequest} onBusy={setSharedJob} onGacha={setSharedGacha} localId={job?.id} localStatus={job?.status} pending={!!pendingAction} />}

            <details key={selectedId} className="panel diagnostic-panel terminal-panel">
              <summary><strong>命令与作业输出</strong>
                {job && jobPresentation && <span className={`job-summary ${job.status}`} role="status">
                  {jobPresentation.icon} {jobPresentation.title}
                </span>}
              </summary>
              <form className="terminal-form" onSubmit={(event) => { event.preventDefault(); void submitAction({ action: "cli", commandLine }); }}>
                <input aria-label="工作台命令" value={commandLine} onChange={(event) => setCommandLine(event.target.value)} spellCheck={false} />
                <button className="primary" disabled={!selected || busy}>发送</button>
              </form>
              {job && jobPresentation ? (
                <>
                  <div className={`job-result ${job.status}`} role="status" aria-live="polite" aria-atomic="true">
                    <span className="job-result-icon" aria-hidden="true">{jobPresentation.icon}</span>
                    <div className="job-result-copy">
                      <strong>{jobPresentation.title}</strong>
                      <span>{job.label}</span>
                      {job.resultMessage ? <span>{job.resultMessage}</span> : job.status === "running" && /^(补给|抽奖|复活|前往|待命|战斗)\s/.test(job.label)
                        ? <span>已受理 Web 作业，正在等待游戏结果。</span> : null}
                    </div>
                    {job.status !== "cancelled" && job.exitCode !== null && <span className="job-result-code">退出码 {job.exitCode}</span>}
                  </div>
                  {job.output && <pre className="terminal-output">{job.output}</pre>}
                </>
              ) : <p className="hint">本页暂无命令输出。</p>}
            </details>
          </div>

          <div className="dashboard-column">
            {selected?.running && <GoalPanel goal={goal} stale={sampleStale} activity={activity}
              ready={!!quick && !!selectedStatus?.bot.ready} reason={selectedStatus?.bot.reason} />}
            <section className="panel monitor-panel">
              {selected ? (
                <RemoteConsole
                  key={selected.id}
                  environment={selected.environment}
                  name={selected.name}
                  running={selected.running}
                />
              ) : (
                <>
                  <div className="panel-heading"><h2>远程控制</h2></div>
                  <p className="hint">选择工作台后连接远程桌面。</p>
                </>
              )}
            </section>

            <RuntimeLogs key={selectedId} endpoint={endpoint} finishedAt={job?.finishedAt} />
          </div>
        </div>
      </section>
    </main>
  );
}
