"use client";

import { useEffect, useId, useMemo, useState } from "react";
import type { MoveKind } from "@/lib/contracts";
import { filterMaps, type MapOption } from "@/lib/map-search";

const destinations: { kind: Extract<MoveKind, "map" | "npc" | "point">; label: string; placeholder: string }[] = [
  { kind: "map", label: "地图", placeholder: "地图名、地区或 ID" },
  { kind: "npc", label: "NPC", placeholder: "输入同图 NPC 名称" },
  { kind: "point", label: "地点", placeholder: "输入同图已配置地点名" },
];

type Catalog = { state: "idle" | "loading" | "error" } | { state: "ready"; maps: MapOption[] };
const resultLimit = 50;

export default function DestinationForm({ disabled, mapOnly, run }: {
  disabled: boolean;
  mapOnly?: boolean;
  run: (kind: MoveKind, target: string) => void;
}) {
  const [destination, setDestination] = useState(destinations[0]);
  const [target, setTarget] = useState("");
  const [catalog, setCatalog] = useState<Catalog>({ state: "idle" });
  const [selection, setSelection] = useState<MapOption | null>(null);
  const [expanded, setExpanded] = useState(false);
  const [active, setActive] = useState(-1);
  const [composing, setComposing] = useState(false);
  const listId = useId();
  const mapMode = destination.kind === "map";
  const query = target.trim();
  const destinationId = selection ? String(selection.id) : query;
  const valid = !composing && (mapMode ? /^[0-9]{1,9}$/.test(destinationId) && Number(destinationId) > 0 : !mapOnly && !!query);
  const show = mapMode && expanded && !!query && !disabled && !composing;
  const matches = useMemo(() => mapMode && !composing && catalog.state === "ready" ? filterMaps(catalog.maps, query) : [],
    [mapMode, composing, catalog, query]);
  const results = show ? matches.slice(0, resultLimit) : [];
  const activeId = results[active] && `${listId}-${results[active].id}`;

  useEffect(() => {
    // 在低高度窗口中输入框可能刚好位于底边，展开时也需把列表带入视口。
    if (show) document.getElementById(activeId ?? `${listId}-dropdown`)?.scrollIntoView({ block: "nearest" });
  }, [show, activeId, listId, results.length]);

  async function openMaps() {
    setExpanded(true);
    if (catalog.state === "loading" || catalog.state === "ready") return;
    setCatalog({ state: "loading" });
    try {
      const response = await fetch("/api/maps", { cache: "no-store" });
      if (!response.ok) throw new Error("地图目录暂时不可用。");
      const data: { maps: MapOption[] } = await response.json();
      setCatalog({ state: "ready", maps: data.maps });
    } catch {
      setCatalog({ state: "error" });
    }
  }

  function choose(map: MapOption) {
    setSelection(map);
    setTarget(map.name);
    setExpanded(false);
    setActive(-1);
  }

  return (
    <form className="move-form destination-form" onSubmit={(event) => {
      event.preventDefault();
      if (!disabled && valid) {
        setExpanded(false);
        run(destination.kind, mapMode ? destinationId : query);
      }
    }}>
      <select aria-label="目的地类型" value={destination.kind} disabled={disabled} onChange={(event) => {
        const selected = destinations.find(({ kind }) => kind === event.target.value);
        if (selected) {
          setDestination(selected);
          setTarget("");
          setSelection(null);
          setActive(-1);
          setExpanded(false);
          setComposing(false);
        }
      }}>
        {destinations.map(({ kind, label }) => <option key={kind} value={kind} disabled={mapOnly && kind !== "map"}>{label}</option>)}
      </select>
      <input aria-label="移动目的地" placeholder={destination.placeholder} value={target} disabled={disabled}
        maxLength={64} autoComplete="off" spellCheck={false}
        role={mapMode ? "combobox" : undefined} aria-autocomplete={mapMode ? "list" : undefined}
        aria-expanded={mapMode ? results.length > 0 : undefined} aria-controls={results.length ? listId : undefined}
        aria-activedescendant={activeId}
        onFocus={() => mapMode ? openMaps() : undefined}
        onClick={() => { if (mapMode) setExpanded(true); }}
        onBlur={() => { setExpanded(false); setActive(-1); }}
        onCompositionStart={() => setComposing(true)} onCompositionEnd={() => setComposing(false)}
        onChange={(event) => {
          setTarget(event.target.value);
          setSelection(null);
          setActive(-1);
          setExpanded(mapMode);
        }}
        onKeyDown={(event) => {
          if (!mapMode || composing || event.nativeEvent.isComposing || event.keyCode === 229) return;
          if (event.key === "Escape") {
            event.preventDefault();
            setExpanded(false);
            setActive(-1);
          } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
            if (!query) return;
            event.preventDefault();
            setExpanded(true);
            const count = Math.min(matches.length, resultLimit);
            if (!count) return;
            if (event.key === "ArrowDown") setActive((active + 1) % count);
            else setActive(active <= 0 ? count - 1 : active - 1);
          } else if (event.key === "Enter" && results[active]) {
            event.preventDefault();
            choose(results[active]);
          }
        }} />
      <button disabled={disabled || !valid}>前往</button>
      {selection && <div className="map-selection" role="status">
        <span>{selection.region || "地区未标注"}</span><code>{selection.id}</code>
      </div>}
      {show && <div className="map-dropdown" id={`${listId}-dropdown`}>
        {catalog.state === "loading" && <p role="status">正在读取地图目录…</p>}
        {catalog.state === "error" && <p role="status">地图目录暂不可用，可直接输入地图 ID。</p>}
        {catalog.state === "ready" && !results.length && <p role="status">没有匹配的地图，可直接输入地图 ID。</p>}
        {results.length > 0 && <>
          <p role="status">{matches.length > resultLimit ? `${matches.length} 个匹配，显示前 ${resultLimit} 个` : `${matches.length} 个匹配`}
            <span>↑↓ 选择 · 回车确认</span>
          </p>
          <ul id={listId} role="listbox" aria-label="地图搜索结果" key={query}>
            {results.map((map, index) => (
              <li key={map.id} id={`${listId}-${map.id}`} role="option" aria-selected={index === active}
                onMouseDown={(event) => event.preventDefault()} onClick={() => choose(map)}>
                <span>{map.name}</span><code>{map.id}</code>
                <small>{map.region || "地区未标注"}</small>
              </li>
            ))}
          </ul>
        </>}
      </div>}
    </form>
  );
}
