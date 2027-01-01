"use client";

import Link from "next/link";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { chatSessions, type ChatCall, type ChatDetail, type ChatLogView, type ChatQuery, type ChatSession, type ChatSummary } from "@/lib/coop/chat-log-view";
import { traceLabels, type TraceStep } from "@/lib/coop/chat-trace";
import type { WorkbenchEnvironment } from "@/lib/workbench-selection";
import styles from "./chat-logs.module.css";

const channels = { party: "队聊", whisper: "私聊" };
const sources = new Map(Object.entries({
  chat: "普通聊天", bot: "托管角色", context: "背景", command: "指令或回执",
  coordination: "协作", director: "导演发言", script: "脚本",
}));
const modes = { ready: "正常", disabled: "未启用", waiting: "协调器不可用" };
const results = {
  generating: "推理中", silent: "沉默", invalid: "输出无效", error: "推理出错", timeout: "超时",
  cancelled: "已取消", dispatching: "提交中", submitted: "已提交", sent: "已发出", failed: "处理失败",
  unconfirmed: "实发未确认",
} satisfies Record<ChatSummary["status"], string>;
const callResults = {
  ...results, pending: "待处理", rejected: "已拒绝", failed: "提交失败",
} satisfies Record<ChatCall["state"], string>;
const queryResults = {
  pending: "查询中", ok: "成功", unavailable: "不可用", rejected: "已拒绝", cancelled: "已取消",
} satisfies Record<ChatQuery["state"], string>;

function time(ms: number) {
  return new Date(ms).toLocaleTimeString("zh-CN", { hour12: false });
}

function duration(row: { elapsedMs?: number }) {
  return row.elapsedMs === undefined ? "—" : `${row.elapsedMs} ms`;
}

function counts(calls: number, queries: number) {
  return `发言调用 ${calls} 次${queries ? ` · 查询 ${queries} 次` : ""}`;
}

const completedSteps = new Set<TraceStep["code"]>([
  "web_submitted", "lua_read", "lua_matched", "lua_validated", "lua_queued", "native_queued", "native_sent",
  "lua_receipt", "lua_published", "web_confirmed",
]);

function DeliveryTrace({ call }: { call: ChatCall }) {
  const steps = call.trace;
  if (!steps?.length) return null;
  const problem = steps.findLast(step => !completedSteps.has(step.code) && step.code !== "web_timeout");
  const last = steps.findLast(step => !step.code.startsWith("web_"));
  let hint = `${steps.length} 项记录`;
  if (call.state === "sent") {
    if (problem) hint = "已匹配实发回执，另有异常记录";
  } else if (problem) hint = traceLabels[problem.code];
  else if (last) hint = `客户端最后记录：${traceLabels[last.code]}`;
  else if (call.state === "unconfirmed") hint = "未找到客户端记录";
  return (
    <details className={styles.trace} open={!!problem || call.state === "unconfirmed"}>
      <summary>发送轨迹 · {hint}</summary>
      {steps.map(({ at, code, slot, depth }, i) => {
        const lua = code.startsWith("lua_");
        const ok = completedSteps.has(code);
        const waiting = code === "web_timeout" || code === "web_late";
        return (
          <div className={styles.step} key={`${code}-${i}`}>
            <time>{time(at)}{!lua && `.${String(at % 1000).padStart(3, "0")}`}</time>
            <span>{lua ? "主控" : code.startsWith("native_") ? "原生" : "Web"}</span>
            <span data-status={ok ? "ok" : waiting ? "unconfirmed" : "failed"}>
              {ok ? "✓" : waiting ? "!" : "×"} {traceLabels[code]}
              {slot !== undefined && ` · 槽 ${slot}`}{depth !== undefined && ` · 队列 ${depth} 条`}
            </span>
          </div>
        );
      })}
      {call.traceIncomplete && <p data-status="unavailable">部分客户端日志不可读，轨迹可能不完整。</p>}
      {call.submittedAt !== undefined && !last && <p>未找到匹配的客户端轨迹，可能尚未写入、已轮换或客户端版本较旧。</p>}
      <p>按处理步骤排列，主控时间精确到秒。轨迹仅供排查，不代替实发回执。</p>
    </details>
  );
}

function Round({ detail }: { detail: ChatDetail }) {
  const { firstStep } = detail;
  return (
    <section className={styles.round} aria-label="本轮模型处理详情">
      <header>
        <p>请求 {time(detail.startedAt)} · 总耗时 {duration(detail)} · 输入 {detail.inputTokens ?? "—"} / 输出 {detail.outputTokens ?? "—"} tokens</p>
        {detail.reason && <p className={styles.reason}>原因：{detail.reason}</p>}
      </header>
      <section>
        <details>
          <summary>模型输入 · {detail.historyCount} 条</summary>
          {detail.scene.history.map((message, index) => (
            <div key={index} className={styles.message} data-focus={message.focus}>
              <b>{message.focus && "本轮 · "}{message.sender} · {message.role === "player" ? "玩家" :
                message.canSpeak ? "本轮候选" : "托管角色（本轮不可发言）"} · {sources.get(message.source) ?? message.source}</b>
              <div>{message.text}</div>
            </div>
          ))}
        </details>
        <details>
          <summary>候选角色 · {detail.scene.actors.length}</summary>
          {detail.scene.actors.map(actor => (
            <div className={styles.message} key={actor.name}>
              <b>{actor.name} · Lv.{actor.level} · {actor.jobName && `${actor.jobName} · `}职业 ID {actor.job}</b>
              <p>{[actor.jobFamily, actor.jobStage !== undefined && `${actor.jobStage} 转`, actor.partyRole].filter(Boolean).join(" · ")}</p>
              <div>{actor.voice}</div>
            </div>
          ))}
        </details>
        <details>
          <summary>系统指令</summary>
          <pre>{detail.instructions}</pre>
        </details>
      </section>
      {(firstStep || detail.queryCount > 0) && <section>
        <h3>工具查询 · {detail.queryCount} 次</h3>
        {firstStep && <>
          <p>首次推理 · {duration(firstStep)} · 输入 {firstStep.inputTokens ?? "—"} / 输出 {firstStep.outputTokens ?? "—"} tokens</p>
          {firstStep.text && <pre>{firstStep.text}</pre>}
        </>}
        {detail.queries.map((query, index) => (
          <div className={styles.call} key={`${index}:${query.id}`}>
            <div className={styles.line}>
              <code>#{index + 1} {query.name} · {query.scope === "reference" ? "游戏图鉴" : query.actor || "未指定角色"}</code>
              <strong data-status={query.state}>{queryResults[query.state]} · {duration(query)}</strong>
            </div>
            <p>调用 ID：{query.id || "—"}</p>
            <p>参数</p>
            <pre>{query.arguments || "（无参数）"}</pre>
            <p>结果</p>
            <details>
              <summary>{query.scope === "reference" ? "原版静态资料" :
                `${query.actor} · ${query.scope === "observable" ? "可观察信息" : query.scope === "private" ? "本人读数" : "状态查询"}`} · 查看查询结果</summary>
              <pre>{query.result ?? (query.state === "pending" ? "等待结果…" : "（无结果）")}</pre>
            </details>
          </div>
        ))}
        {detail.answerMs !== undefined && <p>导演综合回复 · {detail.answerMs} ms</p>}
      </section>}
      <section>
        <h3>发言调用 · {detail.callCount} 次 · 已确认发出 {detail.sentCount} 条</h3>
        <p>提交后，客户端按原消息编号确认发出。已发出不代表对方已收到。</p>
        {detail.calls.map((call, index) => (
          <div className={styles.call} key={`${index}:${call.id}`}>
            <div className={styles.line}>
              <code>#{index + 1} {call.name}</code>
              <strong data-status={call.state}>{callResults[call.state]}</strong>
            </div>
            <pre>{call.arguments || "（无参数）"}</pre>
            <p>调用 ID：{call.id || "—"}{call.replyTo && ` · 原消息：${call.replyTo}`}</p>
            <p>提交 {call.submittedAt === undefined ? "—" : time(call.submittedAt)} · 已确认发出 {call.sentAt === undefined ? "—" : time(call.sentAt)}</p>
            <DeliveryTrace call={call} />
          </div>
        ))}
      </section>
      <section>
        <h3>最终文本 · finalText（不转发）</h3>
        <pre>{detail.finalText || "（无文本）"}</pre>
      </section>
    </section>
  );
}

function Transcript({ session, rounds, expanded, toggle, detail }: {
  session: ChatSession; rounds: ChatSummary[]; expanded: string; toggle: (id: string) => void; detail?: ChatDetail;
}) {
  const list = useRef<HTMLOListElement>(null);
  const follow = useRef(true);
  const latest = session.messages.at(-1)?.seq;
  useLayoutEffect(() => {
    const el = list.current;
    if (el && !expanded && follow.current) el.scrollTop = el.scrollHeight;
  }, [latest, expanded]);
  const turns = new Map(rounds.map((row, index) => [row.id, { row, number: index + 1 }]));
  return (
    <ol className={styles.transcript} ref={list} aria-label="会话消息" onScroll={({ currentTarget: el }) => {
      follow.current = el.scrollHeight - el.scrollTop - el.clientHeight < 32;
    }}>
      {session.messages.map(message => {
        const turn = message.roundId && turns.get(message.roundId);
        const open = turn && expanded === turn.row.id;
        return (
          <li key={message.seq} data-outgoing={message.outgoing}>
            <div className={styles.byline}>
              <b>{message.sender}</b>
              {message.source !== "chat" && <span>{sources.get(message.source) ?? message.source}</span>}
              <time>{time(message.time)}</time>
            </div>
            <div className={styles.bubble}>{message.text}</div>
            {turn && <button className={styles.inspect} aria-expanded={!!open} onClick={() => toggle(open ? "" : turn.row.id)}>
              <span>{open ? "▾" : "▸"} 第 {turn.number} 轮</span>
              <strong data-status={turn.row.status}>{results[turn.row.status]}</strong>
              <span>{duration(turn.row)}</span>
              <span>{counts(turn.row.callCount, turn.row.queryCount)}</span>
            </button>}
            {open && (detail?.id === expanded ? <Round detail={detail} /> : <p role="status">正在读取本轮详情…</p>)}
          </li>
        );
      })}
    </ol>
  );
}

export default function ChatLogs({ environment }: { environment: WorkbenchEnvironment }) {
  const [selected, setSelected] = useState("");
  const [expanded, setExpanded] = useState("");
  const [channel, setChannel] = useState("");
  const [status, setStatus] = useState("");
  const [auto, setAuto] = useState(true);
  const [refresh, setRefresh] = useState(0);
  const [snapshot, setSnapshot] = useState<{ view: ChatLogView; selection: string; at: number }>();
  const [error, setError] = useState("");
  const [expired, setExpired] = useState(false);

  function choose(id: string) {
    setSelected(id);
    setExpanded("");
  }

  useEffect(() => {
    if (expired) return;
    const controller = new AbortController();
    const { signal } = controller;
    const query = selected ? `?session=${encodeURIComponent(selected)}${expanded ? `&id=${encodeURIComponent(expanded)}` : ""}` : "";
    let timer: number | undefined;
    async function load() {
      try {
        const response = await fetch(`/api/fleet/${environment}/llm-logs${query}`, { cache: "no-store", signal });
        if (signal.aborted) return;
        if (response.status === 401 || response.status === 403) {
          setSnapshot(undefined);
          choose("");
          setExpired(true);
          return;
        }
        if (!response.ok) {
          setSnapshot(undefined);
          setError(response.status === 503 ? "日志服务暂不可用，请稍后刷新。" : `读取失败（${response.status}），请重试。`);
          return;
        }
        const view: ChatLogView = await response.json();
        if (signal.aborted) return;
        setSnapshot({ view, selection: selected, at: Date.now() });
        setError("");
      } catch {
        if (!signal.aborted) {
          setSnapshot(undefined);
          setError("无法读取日志，请检查连接并刷新。");
        }
      } finally {
        if (auto && !signal.aborted) timer = window.setTimeout(load, 5000);
      }
    }
    void load();
    return () => {
      controller.abort();
      window.clearTimeout(timer);
    };
  }, [environment, selected, expanded, refresh, auto, expired]);

  if (expired) return (
    <main className="centered">
      <div className="login-card">
        <h1>请重新登录</h1>
        <p>当前没有有效会话，日志已清空。</p>
        <Link className="log-link" href="/">返回工作台登录 →</Link>
      </div>
    </main>
  );

  const view = snapshot?.view;
  const sessions = chatSessions(view?.rows ?? []);
  const visible = sessions.filter(s => (!channel || s.latest.channel === channel) && (!status || s.rounds.some(r => r.status === status)));
  const current = sessions.find(s => s.id === selected);
  const session = view?.session?.id === selected ? view.session : undefined;
  return (
    <main className={`workspace ${styles.page}`}>
      <header className="topbar">
        <div className="workspace-title">
          <h1>LLM 日志</h1>
          {view && <span className={`pill ${view.mode === "ready" ? "online" : ""}`}>{modes[view.mode]}</span>}
          {view?.model && <code>{view.model}</code>}
        </div>
        <nav className={styles.line}>
          <Link className="log-link" href="/">← 返回工作台</Link>
          <div className={`segmented ${styles.switch}`}>
            <Link href="/llm-logs/live" aria-current={environment === "live" ? "page" : undefined}>常驻服</Link>
            <Link href="/llm-logs/dev" aria-current={environment === "dev" ? "page" : undefined}>开发服</Link>
          </div>
        </nav>
      </header>
      <div className={styles.line}>
        <p>最近 30 分钟 · 最多保留 100 轮推理</p>
        <div className={styles.controls}>
          {snapshot && <p>{time(snapshot.at)} 更新</p>}
          <label><input type="checkbox" checked={auto} onChange={event => setAuto(event.target.checked)} />自动刷新 · 5 秒</label>
          <button onClick={() => setRefresh(value => value + 1)}>刷新</button>
        </div>
      </div>
      {error && <div className="error-banner" role="alert">{error}</div>}
      <div className={styles.grid} data-open={!!selected}>
        <section className={styles.panel} aria-label="会话列表">
          <div className={styles.heading}>
            <h2>会话列表 <small>{visible.length}{visible.length !== sessions.length && ` / ${sessions.length}`}</small></h2>
            <div className={styles.filters}>
              <select aria-label="频道" value={channel} onChange={event => { setChannel(event.target.value); choose(""); }}>
                <option value="">全部频道</option>
                {Object.entries(channels).map(([key, label]) => <option key={key} value={key}>{label}</option>)}
              </select>
              <select aria-label="包含处理结果" value={status} onChange={event => { setStatus(event.target.value); choose(""); }}>
                <option value="">全部结果</option>
                {Object.entries(results).map(([key, label]) => <option key={key} value={key}>包含{label}</option>)}
              </select>
            </div>
          </div>
          <div className={styles.list}>
            {!visible.length && <p className={styles.empty}>
              {!view ? (error ? "暂无可显示的数据" : "正在读取日志…") : view.mode === "disabled" ? "该分区尚未启用聊天导演。" :
                view.mode === "waiting" ? "协调器暂不可用，请稍后刷新。" : sessions.length ? "没有符合筛选条件的会话。" : "最近 30 分钟暂无记录。"}
            </p>}
            {visible.map(({ id, latest, title, rounds, calls, queries }) => (
              <button key={id} aria-pressed={selected === id} onClick={() => choose(id)}>
                <span className={styles.line}>
                  <span className={styles.channel} data-channel={latest.channel}>{channels[latest.channel]}</span>
                  <time>{time(latest.startedAt)}</time>
                </span>
                <b>{title}</b>
                <span className={styles.line}>
                  <span>{rounds.length} 轮 · {counts(calls, queries)}</span>
                  <span>最近 <strong data-status={latest.status}>{results[latest.status]}</strong></span>
                </span>
              </button>
            ))}
          </div>
        </section>
        <section className={styles.panel} aria-label="会话详情">
          <div className={`${styles.heading} ${styles.line}`}>
            <div>
              <h2>{current ? <><span className={styles.channel} data-channel={current.latest.channel}>{channels[current.latest.channel]}</span> {current.title}</> : "会话详情"}</h2>
              {current && <p>{current.rounds.length} 轮推理 · {counts(current.calls, current.queries)} · 已确认发出 {current.sent} 条</p>}
            </div>
            {selected && <button className="ghost" onClick={() => choose("")}>返回列表</button>}
          </div>
          {current && session ? <Transcript key={session.id} session={session} rounds={current.rounds}
            expanded={expanded} toggle={setExpanded} detail={view?.detail} /> : <p className={styles.empty} role="status">
            {!selected ? "从左侧选择一个会话，查看对话和每轮处理详情。" : error ? "无法读取详情，请刷新。" :
              snapshot?.selection !== selected ? "正在读取会话…" : "该会话已过期或不存在，请重新选择。"}
          </p>}
        </section>
      </div>
    </main>
  );
}
