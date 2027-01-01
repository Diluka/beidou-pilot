import { useEffect, useState } from "react";
import type { OperationJob } from "@/lib/operations";
import type { JobSnapshot } from "@/lib/jobs";
import { isBotControl } from "@/lib/quick-actions";

const sources = { web: "Web", agent: "Agent · MCP", director: "导演" };
const statuses = {
  queued: "等待派发", running: "执行中", deferred: "已排队，尚未确认执行", accepted: "已受理，非完成确认", succeeded: "成功",
  partial: "部分完成", failed: "失败", cancelled: "已停止", superseded: "已被替代", unknown: "结果未知",
};

type Props = {
  role: string;
  endpoint: string;
  request: <T>(url: string, init?: RequestInit) => Promise<T>;
  onBusy: (job: Pick<JobSnapshot, "role" | "action"> | null) => void;
  onGacha?: (job: OperationJob | null) => void;
  localId?: string;
  localStatus?: JobSnapshot["status"];
  pending: boolean;
};

export default function JobPanel({ role, endpoint, request, onBusy, onGacha, localId, localStatus, pending }: Props) {
  const [jobs, setJobs] = useState<OperationJob[] | null>(null);
  const [blockedOnly, setBlockedOnly] = useState(false);
  const [error, setError] = useState("");
  const [cancelling, setCancelling] = useState("");
  const [notice, setNotice] = useState("");
  const [expanded, setExpanded] = useState("");
  const [output, setOutput] = useState("");
  const blocked = jobs?.filter(job => job.status === "failed" || job.status === "unknown" || job.status === "partial");
  const visible = blockedOnly ? blocked : jobs;
  const selected = visible?.find(job => job.id === expanded);
  const outputId = selected?.id;
  const liveOutput = selected?.status === "queued" || selected?.status === "running" ? selected : null;

  useEffect(() => {
    let active = true;
    let timer: number;
    async function poll() {
      let busy = false;
      try {
        const response = await request<{ jobs: OperationJob[] }>(`${endpoint}/jobs`);
        if (!active) return;
        const rows = response.jobs.filter(job => job.role === role);
        const activeJobs = rows.filter(job => job.id !== localId && (job.status === "queued" || job.status === "running"));
        busy = activeJobs.length > 0;
        onBusy(activeJobs.find(job => !isBotControl(job.action)) ?? activeJobs[0] ?? null);
        onGacha?.(rows.find(job => job.action === "gacha") ?? null);
        setJobs(rows);
        setError("");
      } catch (reason) {
        if (active) setError(reason instanceof Error ? reason.message : "作业刷新失败");
      }
      if (active) timer = window.setTimeout(poll, busy || localStatus === "running" || localStatus === "queued" ? 1500 : 5000);
    }
    if (!pending && !cancelling) void poll();
    return () => {
      active = false;
      window.clearTimeout(timer);
    };
  }, [role, endpoint, request, onBusy, onGacha, localId, localStatus, pending, cancelling]);

  useEffect(() => {
    if (!outputId) return;
    let active = true;
    void request<{ job: JobSnapshot }>(`/api/jobs/${encodeURIComponent(outputId)}`)
      .then(({ job }) => {
        if (job.role !== role || job.id !== outputId) throw new Error("作业输出与当前选择不符。");
        if (active) setOutput(job.output || "暂无输出。");
      })
      .catch(reason => {
        if (active) setOutput(reason instanceof Error ? reason.message : "读取输出失败");
      });
    return () => { active = false; };
  }, [request, role, outputId, liveOutput]);

  async function cancel(id: string) {
    setCancelling(id);
    setNotice("");
    try {
      const { job } = await request<{ job: OperationJob }>(`/api/jobs/${encodeURIComponent(id)}/cancel`, { method: "POST" });
      if (job.role !== role) throw new Error("停止回执与当前工作台不符。");
      setNotice(`停止请求 ${job.id}：${job.resultMessage || statuses[job.status]}。原作业结果以列表为准。`);
    } catch (reason) {
      setNotice(reason instanceof Error ? reason.message : "停止请求失败");
    } finally {
      setCancelling("");
    }
  }

  return <section className="panel">
    <div className="panel-heading"><h2>共享作业</h2><span className="hint">最近在前 · 回执不代表当前目标</span></div>
    <div className="segmented" role="group" aria-label="作业筛选">
      <button aria-pressed={!blockedOnly} onClick={() => setBlockedOnly(false)}>全部作业</button>
      <button aria-pressed={blockedOnly} onClick={() => setBlockedOnly(true)}>阻断日志{blocked ? `（${blocked.length}）` : ""}</button>
    </div>
    {error ? <p className="hint warning" role="alert">刷新失败：{error}。等待重试。</p>
      : !visible?.length ? <p className="hint">{!jobs ? "读取中…" : blockedOnly ? "暂无失败、结果未知或部分完成的作业。" : "暂无作业。"}</p> : null}
    {notice && <p className="hint" role="status">{notice}</p>}
    <div className="shared-jobs">
      {visible?.map(job => <article key={job.id}>
        <header><strong>{sources[job.source]}</strong>{job.label} · {job.action}
          <span className={`job-summary ${job.status}`}>{statuses[job.status]}</span></header>
        <small><time dateTime={job.createdAt}>{new Date(job.createdAt).toLocaleString("zh-CN")}</time> · ID {job.id}</small>
        {job.targetJobId && <small>停止对象 {job.targetJobId}</small>}
        {job.resultMessage}
        {(job.errorCode || job.status === "partial") && <small>
          {job.finishedAt && <>停止于 <time dateTime={job.finishedAt}>{new Date(job.finishedAt).toLocaleString("zh-CN")}</time> </>}
          <code>{job.errorCode ?? job.gacha?.status}</code>{job.requestId && ` · 请求 ${job.requestId}`}
        </small>}
        <footer>
          <button className="ghost" aria-expanded={job.id === expanded} onClick={() => {
            setExpanded(job.id === expanded ? "" : job.id);
            setOutput("读取中…");
          }}>{job.id === expanded ? "收起输出" : "查看输出"}</button>
          {job.canCancel ? <button className="danger" disabled={!!cancelling || pending || !!error}
            onClick={() => void cancel(job.id)}>{cancelling === job.id ? "正在取消…" : "取消作业"}</button>
            : <small>不可取消</small>}
        </footer>
        {job.id === expanded && <pre className="terminal-output">{output}</pre>}
      </article>)}
    </div>
  </section>;
}
