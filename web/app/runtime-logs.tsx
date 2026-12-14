"use client";

import { useEffect, useState } from "react";

export default function RuntimeLogs({ endpoint, finishedAt }: { endpoint: string; finishedAt?: string | null }) {
  const [open, setOpen] = useState(false);
  const [source, setSource] = useState<"container" | "bot">("container");
  const [logs, setLogs] = useState("");
  const [refresh, setRefresh] = useState(0);

  useEffect(() => {
    if (!open || !endpoint) return;
    let active = true;
    async function load() {
      const response = await fetch(`${endpoint}/logs?source=${source}&lines=300`, { cache: "no-store" });
      const body = await response.text();
      if (!response.ok) throw new Error(JSON.parse(body).error?.message || "日志不可用。");
      if (active) setLogs(body || "（暂无日志）");
    }
    void load().catch(error => {
      if (active) setLogs(`日志读取失败：${error instanceof Error ? error.message : "请求失败。"}`);
    });
    return () => { active = false; };
  }, [open, endpoint, source, refresh, finishedAt]);

  return <details className="panel diagnostic-panel logs-panel" onToggle={event => {
    setOpen(event.currentTarget.open);
    if (!event.currentTarget.open) setLogs("");
  }}>
    <summary><strong>运行日志</strong></summary>
    {open && <>
      <div className="logs-toolbar">
        <div className="segmented" role="group" aria-label="日志来源">
          {(["container", "bot"] as const).map(item => <button key={item} aria-pressed={source === item}
            onClick={() => { if (item !== source) { setLogs(""); setSource(item); } }}>
            {item === "container" ? "容器" : "机器人事件"}
          </button>)}
        </div>
        <button className="ghost" onClick={() => setRefresh(value => value + 1)} disabled={!endpoint}>刷新日志</button>
      </div>
      <pre className="logs">{endpoint ? logs || "正在读取日志…" : "选择工作台后读取日志。"}</pre>
    </>}
  </details>;
}
