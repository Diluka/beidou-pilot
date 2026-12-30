import { useEffect, useState } from "react";
import type { CatalogQuery, CatalogResult, CatalogRow } from "@/lib/catalog/types";
import { jobNames } from "@/lib/management";

const fields = [
  ["job", "职业编号"], ["minLevel", "最低等级"], ["maxLevel", "最高等级"],
  ["skillId", "技能编号"], ["equipmentId", "装备编号"],
] as const;
const pageSize = 20;
const status = { running: "运行中", stopped: "已停止", error: "异常", unknown: "未知" };
const freshness = { current: "近期记录", historical: "历史记录", unknown: "档案未知" };

function time(value: number | null) {
  return value === null ? "未知" : new Date(value).toLocaleString("zh-CN", { hour12: false });
}

function summary(row: CatalogRow) {
  return <>
    <strong>{row.name} · {row.characterName ?? "角色未知"}</strong>
    <span>{row.job === null ? "职业未知" : `${jobNames[row.job] ?? "职业"} (${row.job})`} · Lv. {row.level ?? "未知"}</span>
    <span>实例{status[row.status]} · {freshness[row.freshness]}</span>
    <small>基本信息：{time(row.observedAt)}</small>
  </>;
}

type View = { filters: CatalogQuery; offset: number; name?: string };

export default function CatalogPanel({ environment, roles, onSelect }: {
  environment: CatalogQuery["environment"];
  roles: { id: string }[];
  onSelect: (id: string) => void;
}) {
  const [view, setView] = useState<View>({ filters: { environment }, offset: 0 });
  const [response, setResponse] = useState<{ view: View; result?: CatalogResult; error?: string } | null>(null);
  const current = response?.view === view ? response : null;
  const result = current?.result;
  const { offset, name, filters } = view;
  const detail = name && result?.items.find(row => row.name === name);

  useEffect(() => {
    const controller = new AbortController();
    const params = new URLSearchParams({ environment });
    if (view.name) params.set("name", view.name);
    else {
      for (const [field] of fields) {
        const value = view.filters[field];
        if (value !== undefined) params.set(field, String(value));
      }
      params.set("offset", String(view.offset));
      params.set("limit", String(pageSize));
    }
    async function load() {
      try {
        const res = await fetch(`/api/workbenches/catalog?${params}`, { cache: "no-store", signal: controller.signal });
        const body: (CatalogResult & { ok: true }) | { ok: false; error: { message: string } } = await res.json();
        if (controller.signal.aborted) return;
        if (res.ok && body.ok) setResponse({ view, result: body });
        else setResponse({ view, error: body.ok ? "档案查询失败" : body.error.message });
      } catch {
        if (!controller.signal.aborted) setResponse({ view, error: "无法读取角色档案，请刷新重试。" });
      }
    }
    void load();
    return () => controller.abort();
  }, [environment, view]);

  return <section className="panel catalog" aria-label="角色档案">
    <div className="panel-heading">
      <h2>{environment === "dev" ? "开发服" : "常驻服"} · 角色档案</h2>
      <div className="workspace-title">
        {name && <button onClick={() => setView({ filters, offset })}>返回列表</button>}
        <button onClick={() => setView({ ...view })}>刷新档案</button>
      </div>
    </div>
    <p className="muted">离线时仅供查阅历史记录。实例停止不代表账号空闲。技能、装备分别记录，未核对不代表没有。</p>
    <form hidden={!!name} onSubmit={event => {
      event.preventDefault();
      const data = new FormData(event.currentTarget);
      const next: CatalogQuery = { environment };
      for (const [field] of fields) {
        const value = data.get(field);
        if (value) next[field] = Number(value);
      }
      setView({ filters: next, offset: 0 });
    }} onReset={() => setView({ filters: { environment }, offset: 0 })}>
      {fields.map(([field, label]) => <label key={field}>{label}
        <input name={field} type="number" min={field === "job" ? 0 : 1} placeholder="不限"
          list={field === "job" ? "catalog-jobs" : undefined} />
      </label>)}
      <datalist id="catalog-jobs">
        {Object.entries(jobNames).map(([id, label]) => <option key={id} value={id}>{label}</option>)}
      </datalist>
      <div className="workspace-title"><button type="submit" className="primary">筛选</button><button type="reset">重置</button></div>
    </form>
    {!current && <p role="status">正在查询{name}档案…</p>}
    {current?.error && <p role="alert" className="error-banner">{current.error}</p>}
    {result && !name && <>
      <div className="panel-heading">
        <span role="status">共 {result.total} 个工作台 · {result.unknownCount > 0 && `另有 ${result.unknownCount} 个无法判断是否匹配 · `}采集于 {time(result.collectedAt)}</span>
        {(offset > 0 || result.total > pageSize) && <div className="workspace-title">
          <button disabled={!offset} onClick={() => setView({ filters, offset: offset - pageSize })}>上一页</button>
          第 {offset / pageSize + 1} 页
          <button disabled={offset + pageSize >= result.total} onClick={() => setView({ filters, offset: offset + pageSize })}>下一页</button>
        </div>}
      </div>
      {!result.items.length && <p className="empty">没有符合条件的工作台。</p>}
      <div className="catalog-results">
        {result.items.map(row => <button key={row.id} onClick={() => setView({ filters, offset, name: row.name })}>
          {summary(row)}
          <span>地图 {row.mapId ?? "未知"} · 频道 {row.channel ?? "未知"}</span>
          {row.skills.length > 0 && <small>技能 · {freshness[row.skillsFreshness]}：{time(row.skillsAt)}</small>}
          {row.skills.map(skill => <span key={skill.id}>{skill.name ?? skill.id} Lv. {skill.level}</span>)}
          {row.equipment.length > 0 && <small>装备 · {freshness[row.equipmentFreshness]}：{time(row.equipmentAt)}</small>}
          {row.equipment.map(item => <span key={item.slot}>{item.name ?? item.id}</span>)}
          <span className="catalog-link">查看档案 →</span>
        </button>)}
      </div>
    </>}
    {name && result && !detail && <p role="status">找不到工作台 {name}，请返回列表刷新。</p>}
    {detail && <>
      <div className="panel-heading">
        <div className="catalog-summary">
          {summary(detail)}
          <span>角色编号 {detail.characterId ?? "未知"} · 地图 {detail.mapId ?? "未知"} · 频道 {detail.channel ?? "未知"}</span>
          <small>来源：{detail.source === "client" ? "客户端" : "未知"} · 频道核对：{time(detail.channelAt)}</small>
        </div>
        {roles.some(role => role.id === detail.id)
          ? <button className="primary" onClick={() => onSelect(detail.id)}>选中工作台</button>
          : <span>请先刷新工作台列表</span>}
      </div>
      <div className="catalog-details">
        <section>
          <h3>技能 · {detail.skillsComplete ? "已核对" : "未核对"}</h3>
          <small>{freshness[detail.skillsFreshness]}：{time(detail.skillsAt)}</small>
          {detail.skillsComplete && !detail.skills.length && <p>无技能</p>}
          {detail.skills.map(skill => <p key={skill.id}>{skill.name ?? "名称未知"}（{skill.id}） · Lv. {skill.level}</p>)}
        </section>
        <section>
          <h3>装备 · {detail.equipmentComplete ? "已核对" : "未核对"}</h3>
          <small>{freshness[detail.equipmentFreshness]}：{time(detail.equipmentAt)}</small>
          {detail.equipmentComplete && !detail.equipment.length && <p>无装备</p>}
          {detail.equipment.map(item => <p key={item.slot}>槽位 {item.slot} · {item.name ?? "名称未知"}（{item.id}）</p>)}
        </section>
      </div>
    </>}
  </section>;
}
