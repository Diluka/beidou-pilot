"use client";

import { useEffect, useState } from "react";
import { groups, jobs, moduleKeys, needsRoute, presetName, presets, type Management } from "@/lib/management";
import type { BotReadiness } from "@/lib/bot-readiness";
import { combatReason, type MoveTargets } from "@/lib/quick-actions";

async function requestSettings(endpoint: string, draft?: Management): Promise<Management> {
  const response = await fetch(`${endpoint}/management`, draft ? {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ enabled: draft.enabled, targetJob: draft.targetJob, revision: draft.revision }),
  } : { cache: "no-store" });
  const body = await response.json();
  if (!response.ok || !body.ok) throw new Error(body.error?.message || "无法读取托管设置。");
  return body.settings;
}

function skillIssue(reason: string) {
  const unsupported = ["skill_resource_unavailable", "skill_range_unverified", "skill_level_unverified"];
  const unknown = ["skills_unavailable", "weapon_unknown", "mp_unknown"];
  const kind = unsupported.includes(reason) ? "客户端能力暂不支持" : unknown.includes(reason) ? "待核实" : "角色条件不满足";
  return `${kind}：${combatReason(reason)}`;
}

export default function ManagementPanel({ endpoint, running, bot, targets }: {
  endpoint: string; running: boolean; bot?: BotReadiness; targets?: MoveTargets | null;
}) {
  const [saved, setSaved] = useState<Management | null>(null);
  const [draft, setDraft] = useState<Management | null>(null);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");
  const [reload, setReload] = useState(0);
  useEffect(() => {
    let active = true;
    requestSettings(endpoint).then((settings) => {
      if (active) { setSaved(settings); setDraft(settings); }
    }, (failure: Error) => { if (active) setError(failure.message); });
    return () => { active = false; };
  }, [endpoint, reload]);

  async function save(settings: Management) {
    setSaving(true);
    setError("");
    try {
      const result = await requestSettings(endpoint, settings);
      setSaved(result);
      setDraft(result);
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : "保存失败。");
    } finally {
      setSaving(false);
    }
  }

  const current = running && bot?.ready ? bot.management : undefined;
  const applied = current && current === saved?.revision;
  const missing = saved && needsRoute(saved.enabled) && !saved.targetJob;
  const state = !saved ? error ? "读取失败" : "读取中…" : missing ? "请先选择四转目标或关闭 SP 和转职" :
    !running ? "启动后生效" : applied ? "已生效" : bot?.ready && !current ? "客户端未回报设置，请检查镜像版本" : "等待主控确认";
  const preset = draft && presetName(draft.enabled);
  const dirty = saved !== draft;
  return <details className="panel fleet-panel management">
    <summary>
      <strong>托管设置</strong>
      {saved && <span>{presetName(saved.enabled)} · {saved.enabled.length} 项</span>}
      <span className={applied ? "pill online" : "pill"}>{state}</span>
      {current && !applied && <span>上次主控回报：{presetName(current.split(":")[0].split(","))}</span>}
      {dirty && <span>有未保存的修改</span>}
    </summary>
    {error && <p role="alert" className="error-banner">{error} <button onClick={() => {
      setSaved(null);
      setDraft(null);
      setError("");
      setReload(reload + 1);
    }}>{saved ? "放弃草稿并刷新" : "重试"}</button></p>}
    {draft && saved && <fieldset disabled={saving}>
      <div className="management-row">
        {Object.entries(presets).map(([label, enabled]) => <button key={label} aria-pressed={preset === label}
          onClick={() => setDraft({ ...draft, enabled })}>{label}</button>)}
        <span>{preset === "自定义" ? "自定义 · " : ""}已选 {draft.enabled.length} / {moduleKeys.length}</span>
      </div>
      <p>入图后主控常驻，默认不托管。保存后只授权勾选的项目。仅狩猎只在当前地图战斗，可用已有恢复药品与技能，死亡后停止。</p>
      <p>「全权托管」包括装备买卖、购买宠物、消费游戏点券、指导书兑换和消耗栏扩容。扩容还需开启「消费游戏点券」，每次花费 6,800 点券增加 8 格，每天最多自动购买一次。</p>
      <p>「出售杂物」也会清理普通回城卷、闲置弹药，并在安全地点丢弃本职业用不到的指定禁售药。清包会检查已有库存。</p>
      <div className="management-grid">
        {groups.map(([title, options]) => <section key={title}>
          <h3>{title}</h3>
          {Object.entries(options).map(([key, label]) => <label key={key}>
            <input type="checkbox" checked={draft.enabled.includes(key)} onChange={(event) => setDraft({ ...draft,
              enabled: event.target.checked ? [...draft.enabled, key] : draft.enabled.filter((item) => item !== key),
            })} />{label}
          </label>)}
        </section>)}
        <section><h3>攻击能力 · 当前读数</h3>
          {current && !current.split(":")[0].split(",").includes("hunt") ? "设置已关闭" :
            !targets ? "等待入图和主控读数" : !targets.huntLoadoutSupported ? "客户端能力暂不支持" : <>
              {targets.huntUnavailable && <p>{skillIssue(targets.huntUnavailable)}</p>}
              {targets.autoSkillId === 0 && <p>普通攻击可用</p>}
              {targets.skills.map((skill) => <p key={skill.id}>{skill.name} Lv.{skill.level} · {skill.unavailableReason ? skillIssue(skill.unavailableReason) : "可用"}</p>)}
            </>}
        </section>
      </div>
      <div className="management-row">
        {needsRoute(draft.enabled) && <label>四转目标（SP / 转职）
          <select value={draft.targetJob ?? ""} onChange={(event) => setDraft({ ...draft, targetJob: Number(event.target.value) || null })}>
            <option value="">请选择职业</option>
            {Object.entries(jobs).map(([id, name]) => <option key={id} value={id}>{name} · {id}</option>)}
          </select>
        </label>}
        <button className="primary" disabled={needsRoute(draft.enabled) && !draft.targetJob} onClick={() => void save(draft)}>
          {saving ? "正在保存…" : "保存托管设置"}
        </button>
        {dirty && <button onClick={() => { setDraft(saved); setError(""); }}>撤销修改</button>}
      </div>
    </fieldset>}
  </details>;
}
