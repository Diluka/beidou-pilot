"use client";

import { useState } from "react";
import type { MoveKind } from "@/lib/contracts";

const destinations: { kind: Extract<MoveKind, "map" | "npc" | "point">; label: string; placeholder: string }[] = [
  { kind: "map", label: "地图", placeholder: "输入地图 ID" },
  { kind: "npc", label: "NPC", placeholder: "输入同图 NPC 名称或 ID" },
  { kind: "point", label: "地点", placeholder: "输入同图已配置地点名" },
];

export default function LegacyMoveForm({ disabled, run }: {
  disabled: boolean;
  run: (kind: MoveKind, target: string) => void;
}) {
  const [destination, setDestination] = useState(destinations[0]);
  const [target, setTarget] = useState("");
  const valid = destination.kind === "map"
    ? /^[0-9]{1,9}$/.test(target.trim()) && Number(target) > 0
    : Boolean(target.trim());

  return (
    <form className="move-form legacy-move-form" onSubmit={(event) => {
      event.preventDefault();
      if (!disabled && valid) run(destination.kind, target.trim());
    }}>
      <select aria-label="目的地类型" value={destination.kind} disabled={disabled} onChange={(event) => {
        const selected = destinations.find(({ kind }) => kind === event.target.value);
        if (selected) {
          setDestination(selected);
          setTarget("");
        }
      }}>
        {destinations.map(({ kind, label }) => <option key={kind} value={kind}>{label}</option>)}
      </select>
      <input aria-label="移动目的地" placeholder={destination.placeholder} value={target} disabled={disabled}
        maxLength={destination.kind === "map" ? 9 : 64} inputMode={destination.kind === "map" ? "numeric" : "text"}
        onChange={(event) => setTarget(event.target.value)} />
      <button disabled={disabled || !valid}>前往</button>
    </form>
  );
}
