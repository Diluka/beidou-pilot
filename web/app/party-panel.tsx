"use client";

import { useEffect, useState } from "react";
import type { PartyAction } from "@/lib/contracts";
import type { CharacterIdentity, PartySnapshot } from "@/lib/quick-actions";

const capacity = 6;

export default function PartyPanel({ endpoint, identity, disabled, run }: {
  endpoint: string;
  identity: CharacterIdentity;
  disabled: boolean;
  run: (action: PartyAction) => void;
}) {
  const { instanceId, characterId } = identity;
  const [party, setParty] = useState<PartySnapshot | null>(null);
  const [error, setError] = useState("");
  const [targetId, setTargetId] = useState<number | null>(null);

  useEffect(() => {
    const params = new URLSearchParams({ instanceId, characterId: String(characterId) });
    let active = true;
    let timer: number | undefined;
    let previous: PartySnapshot | undefined;
    async function poll() {
      try {
        const response = await fetch(`${endpoint}/party?${params}`, { cache: "no-store" });
        const body = await response.json() as { party?: PartySnapshot; error?: { message: string } };
        if (!active) return;
        const next = body.party;
        if (!response.ok || !next) throw new Error(body.error?.message ?? "队伍读取失败。");
        if (previous?.sceneGeneration !== next.sceneGeneration || previous.mapId !== next.mapId ||
            previous.partyGeneration !== next.partyGeneration || previous.role !== next.role ||
            !next.playersComplete || next.members.length >= capacity) {
          setTargetId(null);
        } else {
          setTargetId((id) => next.players.some((player) => player.id === id) ? id : null);
        }
        previous = next;
        setParty(next);
        setError("");
      } catch (reason) {
        if (!active) return;
        setParty(null);
        setTargetId(null);
        setError(reason instanceof Error ? reason.message : "队伍读取失败。");
      }
      timer = window.setTimeout(poll, 3000);
    }
    void poll();
    return () => {
      active = false;
      window.clearTimeout(timer);
    };
  }, [endpoint, instanceId, characterId]);

  if (error) return <p className="hint warning" role="alert">{error} 将自动重试。</p>;
  if (!party) return <p className="hint" role="status">正在读取队伍…</p>;
  if (party.role === "unknown") return <p className="hint warning" role="status">暂时无法确认队伍身份，正在等待刷新。</p>;

  const { role, partyId, members, players, leaderId, sceneGeneration, partyGeneration } = party;
  const context = { instanceId, characterId, sceneGeneration, partyGeneration };
  const selected = players.find((player) => player.id === targetId);
  return (
    <div className="tab-actions party-panel">
      <strong>{role === "none" ? "当前未组队" : `队伍 #${partyId} · ${members.length}/${capacity} 人`}</strong>
      {members.length > 0 && (
        <ul aria-label="队伍成员">
          {members.map(({ id, name, level }) => (
            <li key={id}>
              <span>{name ?? `角色 #${id}`}{id === characterId && "（我）"}</span>
              <span className="hint">{level === null ? "等级未知" : `Lv.${level}`}</span>
              {id === leaderId && <strong>队长</strong>}
            </li>
          ))}
        </ul>
      )}
      {role === "member" ? (
        <button disabled={disabled} onClick={() => run({ action: "party-leave", ...context })}>退出队伍</button>
      ) : members.length >= capacity ? <p className="hint">队伍已满。</p>
        : !party.playersComplete ? <p className="hint warning">同图玩家列表不完整，暂时无法邀请。</p>
        : !players.length ? <p className="hint">当前地图暂无可邀请的玩家。</p> : (
          <>
            <div className="ref-row">
              <select aria-label="同图玩家" value={selected?.id ?? ""} disabled={disabled}
                onChange={(event) => setTargetId(Number(event.target.value))}>
                <option value="">请选择同图玩家</option>
                {players.map(({ id, name, level }) => (
                  <option key={id} value={id}>{name} · {level === null ? "等级未知" : `Lv.${level}`}</option>
                ))}
              </select>
              <button className="primary" disabled={disabled || !selected} onClick={() => {
                if (!selected) return;
                setTargetId(null);
                run({ action: "party-invite", ...context, targetId: selected.id });
              }}>邀请入队</button>
            </div>
            <p className="hint">{role === "none" && "首次邀请时服务器会自动建队。"}是否入队以成员列表为准。</p>
          </>
        )}
      {role === "leader" && (
        <button className="danger" disabled={disabled} onClick={() => {
          if (window.confirm(`确定解散队伍 #${partyId} 吗？所有成员都会离队。`)) run({ action: "party-disband", ...context });
        }}>解散队伍</button>
      )}
      {disabled && <p className="hint">工作台作业进行中，结束后可操作队伍。</p>}
    </div>
  );
}
