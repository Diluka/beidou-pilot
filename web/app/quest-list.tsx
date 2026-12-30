"use client";

import { useState } from "react";
import { filterQuests, type QuestChoices } from "@/lib/quick-actions";

type QuestQuery = { state: "idle" | "loading" } | { state: "error"; message: string } | { state: "ready"; choices: QuestChoices };

export default function QuestList({ endpoint, disabled }: { endpoint: string; disabled: boolean }) {
  const [query, setQuery] = useState<QuestQuery>({ state: "idle" });
  const [search, setSearch] = useState("");
  const filtered = query.state === "ready" ? filterQuests(query.choices, search) : null;

  async function load() {
    if (query.state === "loading") return;
    setQuery({ state: "loading" });
    setSearch("");
    try {
      const response = await fetch(`${endpoint}/quests`, { cache: "no-store" });
      const data = await response.json() as { quests?: QuestChoices; error?: { message: string } };
      if (!response.ok || !data.quests) throw new Error(data.error?.message ?? "任务列表读取失败。");
      setQuery({ state: "ready", choices: data.quests });
    } catch (error) {
      setQuery({ state: "error", message: error instanceof Error ? error.message : "任务列表读取失败。" });
    }
  }

  return (
    <div className="quest-list">
      <button type="button" onClick={() => void load()} disabled={disabled || query.state === "loading"}>
        {query.state === "idle" ? "读取任务列表" : "刷新任务列表"}
      </button>
      {query.state === "loading" && <p className="hint" role="status">正在读取当前角色的任务…</p>}
      {query.state === "error" && <p className="hint warning" role="alert">{query.message}</p>}
      {filtered && (
        <>
          <input aria-label="搜索任务" value={search} placeholder="按任务名称或 ID 搜索"
            onChange={(event) => setSearch(event.target.value)} />
          {(["accepted", "available"] as const).map((group) => filtered[group].length > 0 && (
            <div key={group}>
              <strong>{group === "accepted" ? "已接" : "符合接取条件（静态核验）"}</strong>
              <ul>{filtered[group].map(({ id, name }) => <li key={id}>{name}（{id}）</li>)}</ul>
            </div>
          ))}
          {!filtered.accepted.length && !filtered.available.length && (
            <p className="hint" role="status">{search.trim() ? "没有匹配的任务。" : "当前没有可显示的任务。"}</p>
          )}
          {filtered.incomplete && <p className="hint warning">原版任务记录不完整，未列出静态可接任务。</p>}
          {filtered.available.length > 0 && <p className="hint">可接任务只核对客户端可见条件，不是服务端完整清单。</p>}
        </>
      )}
    </div>
  );
}
