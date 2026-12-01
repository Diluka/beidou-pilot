"use client";

import { useState } from "react";
import { filterQuests, type CharacterIdentity, type QuestChoices } from "@/lib/quick-actions";

type QuestQuery = { state: "idle" | "loading" } | { state: "error"; message: string } | { state: "ready"; choices: QuestChoices };

export default function QuestPicker({ endpoint, identity, disabled, run, runExact }: {
  endpoint: string;
  identity: CharacterIdentity;
  disabled: boolean;
  run: (questId: number) => void;
  runExact: (selector: string) => void;
}) {
  const [selector, setSelector] = useState("");
  const [selectorMissing, setSelectorMissing] = useState(false);
  const [query, setQuery] = useState<QuestQuery>({ state: "idle" });
  const [search, setSearch] = useState("");
  const [selectedId, setSelectedId] = useState("");
  const filtered = query.state === "ready" ? filterQuests(query.choices, search) : null;
  const options = (filtered?.accepted.length ?? 0) + (filtered?.available.length ?? 0);
  const selection = [...(filtered?.accepted ?? []), ...(filtered?.available ?? [])].find((quest) => String(quest.id) === selectedId);

  async function load() {
    if (query.state === "loading") return;
    setQuery({ state: "loading" });
    setSearch("");
    setSelectedId("");
    try {
      const params = new URLSearchParams({ instanceId: identity.instanceId, characterId: String(identity.characterId) });
      const response = await fetch(`${endpoint}/quests?${params}`, { cache: "no-store" });
      const data = await response.json() as { quests?: QuestChoices; error?: { message: string } };
      if (!response.ok || !data.quests) throw new Error(data.error?.message ?? "任务列表读取失败。");
      setQuery({ state: "ready", choices: data.quests });
    } catch (error) {
      setQuery({ state: "error", message: error instanceof Error ? error.message : "任务列表读取失败。" });
    }
  }

  return (
    <div className="quest-picker">
      <label className="field-label" htmlFor="quest-selector">精确任务名称或 ID</label>
      <form className="ref-row" onSubmit={(event) => {
        event.preventDefault();
        if (disabled) return;
        const target = selector.trim();
        if (!target) {
          setSelectorMissing(true);
          return;
        }
        runExact(target);
      }}>
        <input id="quest-selector" value={selector} maxLength={64} disabled={disabled} aria-required="true"
          aria-invalid={selectorMissing || undefined} aria-describedby={selectorMissing ? "quest-selector-error" : undefined}
          onChange={(event) => {
            setSelector(event.target.value);
            if (event.target.value.trim()) setSelectorMissing(false);
          }} />
        <button type="submit" className="primary" disabled={disabled}>执行指定任务</button>
      </form>
      {selectorMissing && <p id="quest-selector-error" className="hint warning" role="alert">请输入精确任务名称或任务 ID；不知道名称或编号时，可先读取任务列表。</p>}
      <button type="button" className="quest-query" onClick={() => void load()} disabled={disabled || query.state === "loading"}>
        {query.state === "idle" ? "读取任务列表" : "刷新任务列表"}
      </button>
      {query.state === "loading" && <p className="hint" role="status">正在读取当前角色的任务…</p>}
      {query.state === "error" && <p className="hint warning" role="alert">{query.message}</p>}
      {filtered && (
        <>
          <input aria-label="搜索任务" value={search} placeholder="按任务名称或 ID 搜索" onChange={(event) => {
            setSearch(event.target.value);
            setSelectedId("");
          }} />
          <div className="ref-row">
            <select aria-label="选择任务" value={selection ? selectedId : ""} disabled={!options || disabled} onChange={(event) => setSelectedId(event.target.value)}>
              <option value="">请选择任务</option>
              {filtered.accepted.length > 0 && <optgroup label="已接">
                {filtered.accepted.map(({ id, name }) => <option key={id} value={id}>{name}（{id}）</option>)}
              </optgroup>}
              {filtered.available.length > 0 && <optgroup label="符合接取条件（静态核验）">
                {filtered.available.map(({ id, name }) => <option key={id} value={id}>{name}（{id}）</option>)}
              </optgroup>}
            </select>
            <button type="button" className="primary" disabled={!selection || disabled} onClick={() => {
              if (!selection) return;
              setSelectedId("");
              run(selection.id);
            }}>执行所选任务</button>
          </div>
          {!options && <p className="hint" role="status">{search.trim() ? "没有匹配的任务。" : "当前没有可选任务。"}</p>}
          {filtered.incomplete && <p className="hint warning">原版任务记录不完整，未列出静态可接任务。</p>}
          {filtered.available.length > 0 && <p className="hint">可接任务只核对客户端可见条件，不是服务端完整清单。</p>}
        </>
      )}
    </div>
  );
}
