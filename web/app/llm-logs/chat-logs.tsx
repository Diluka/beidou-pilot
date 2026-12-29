"use client";

import Link from "next/link";
import { useEffect, useState } from "react";
import type { ChatCall, ChatDetail, ChatLogView, ChatSummary } from "@/lib/coop/chat-log-view";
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

function time(ms: number) {
  return new Date(ms).toLocaleTimeString("zh-CN", { hour12: false });
}

function duration(row: ChatSummary) {
  return row.elapsedMs === undefined ? "—" : `${row.elapsedMs} ms`;
}

function Round({ detail }: { detail: ChatDetail }) {
  return (
    <article className={styles.round}>
      <header>
        <div className={styles.line}>
          <h2>{detail.sender} · {channels[detail.channel]}</h2>
          <strong data-status={detail.status}>{results[detail.status]}</strong>
        </div>
        <p>{time(detail.startedAt)} · 耗时 {duration(detail)} · 输入 {detail.inputTokens ?? "—"} / 输出 {detail.outputTokens ?? "—"} tokens</p>
        {detail.reason && <p className={styles.reason}>原因：{detail.reason}</p>}
      </header>
      <section>
        <h3>输入历史 · {detail.historyCount} 条</h3>
        {detail.scene.history.map((message, index) => (
          <div key={index} className={styles.message} data-focus={message.focus}>
            <b>{message.focus && "本轮 · "}{message.sender} · {sources.get(message.source) ?? message.source}</b>
            <div>{message.text}</div>
          </div>
        ))}
        <details>
          <summary>候选角色 · {detail.scene.actors.length}</summary>
          {detail.scene.actors.map(actor => (
            <div className={styles.message} key={actor.name}>
              <b>{actor.name} · Lv.{actor.level} · 职业 ID {actor.job}</b>
              <div>{actor.voice}</div>
            </div>
          ))}
        </details>
        <details>
          <summary>系统指令</summary>
          <pre>{detail.instructions}</pre>
        </details>
      </section>
      <section>
        <h3>工具调用 · {detail.callCount} 次 · 实发 {detail.sentCount} 条</h3>
        <p>提交后，客户端按原消息编号确认发出。已发出不代表对方已收到。</p>
        {detail.calls.map((call, index) => (
          <div className={styles.call} key={`${index}:${call.id}`}>
            <div className={styles.line}>
              <code>#{index + 1} {call.name}</code>
              <strong data-status={call.state}>{callResults[call.state]}</strong>
            </div>
            <pre>{call.arguments || "（无参数）"}</pre>
            <p>调用 ID：{call.id || "—"}{call.replyTo && ` · 原消息：${call.replyTo}`}</p>
            <p>提交 {call.submittedAt === undefined ? "—" : time(call.submittedAt)} · 实发 {call.sentAt === undefined ? "—" : time(call.sentAt)}</p>
          </div>
        ))}
      </section>
      <section>
        <h3>最终文本 · finalText（不转发）</h3>
        <pre>{detail.finalText || "（无文本）"}</pre>
      </section>
    </article>
  );
}

export default function ChatLogs({ environment }: { environment: WorkbenchEnvironment }) {
  const [selected, setSelected] = useState("");
  const [channel, setChannel] = useState("");
  const [status, setStatus] = useState("");
  const [auto, setAuto] = useState(true);
  const [refresh, setRefresh] = useState(0);
  const [snapshot, setSnapshot] = useState<{ view: ChatLogView; id: string; at: number }>();
  const [error, setError] = useState("");
  const [expired, setExpired] = useState(false);

  useEffect(() => {
    if (expired) return;
    const controller = new AbortController();
    const { signal } = controller;
    const query = selected ? `?id=${encodeURIComponent(selected)}` : "";
    let timer: number | undefined;
    async function load() {
      try {
        const response = await fetch(`/api/fleet/${environment}/llm-logs${query}`, { cache: "no-store", signal });
        if (signal.aborted) return;
        if (response.status === 401 || response.status === 403) {
          setSnapshot(undefined);
          setSelected("");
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
        setSnapshot({ view, id: selected, at: Date.now() });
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
  }, [environment, selected, refresh, auto, expired]);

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
  const rows = view?.rows.filter(row => (!channel || row.channel === channel) && (!status || row.status === status)) ?? [];
  const detail = selected && view?.detail?.id === selected ? view.detail : undefined;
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
        <div className={styles.controls}>
          <select aria-label="频道" value={channel} onChange={event => { setChannel(event.target.value); setSelected(""); }}>
            <option value="">全部频道</option>
            {Object.entries(channels).map(([key, label]) => <option key={key} value={key}>{label}</option>)}
          </select>
          <select aria-label="处理结果" value={status} onChange={event => { setStatus(event.target.value); setSelected(""); }}>
            <option value="">全部结果</option>
            {Object.entries(results).map(([key, label]) => <option key={key} value={key}>{label}</option>)}
          </select>
        </div>
        <div className={styles.controls}>
          {snapshot && <p>上次更新 {time(snapshot.at)}</p>}
          <label><input type="checkbox" checked={auto} onChange={event => setAuto(event.target.checked)} />每 5 秒自动刷新</label>
          <button onClick={() => setRefresh(value => value + 1)}>刷新</button>
        </div>
      </div>
      {error && <div className="error-banner" role="alert">{error}</div>}
      <div className={styles.grid}>
        <section className={styles.panel}>
          <div className={styles.heading}>
            <h2>推理轮次 · {rows.length} / {view?.rows.length ?? 0}</h2>
            <p>每区仅在内存保留最近 30 分钟内的 100 轮。</p>
          </div>
          <div className={styles.list}>
            {!rows.length && <p className={styles.empty}>
              {!view ? (error ? "暂无可显示的数据" : "正在读取日志…") : view.mode === "disabled" ? "该分区尚未启用聊天导演。" :
                view.mode === "waiting" ? "协调器暂不可用，请稍后刷新。" : view.rows.length ? "没有符合筛选条件的轮次。" : "最近 30 分钟暂无记录。"}
            </p>}
            {rows.map(row => (
              <button key={row.id} aria-pressed={selected === row.id} onClick={() => setSelected(row.id)}>
                <span className={styles.line}>
                  <span><time>{time(row.startedAt)}</time> · {channels[row.channel]}</span>
                  <strong data-status={row.status}>{results[row.status]}</strong>
                </span>
                <span><b>{row.sender}</b> → 候选：{row.actors.join("、") || "无"}</span>
                <span>耗时 {duration(row)} · 调用 {row.callCount} 次 · 实发 {row.sentCount} 条</span>
              </button>
            ))}
          </div>
        </section>
        <section className={styles.panel} aria-label="轮次详情">
          <div className={`${styles.heading} ${styles.line}`}>
            <h2>轮次详情</h2>
            {selected && <button className="ghost" onClick={() => setSelected("")}>关闭详情</button>}
          </div>
          {detail ? <Round key={detail.id} detail={detail} /> : <p className={styles.empty} role="status">
            {!selected ? "选择一轮，查看输入历史、工具调用和最终文本。" : error ? "无法读取详情，请刷新。" :
              snapshot?.id !== selected ? "正在读取详情…" : "该轮记录已过期或不存在，请重新选择。"}
          </p>}
        </section>
      </div>
    </main>
  );
}
