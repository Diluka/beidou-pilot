import type { HuntTeamView } from "@/lib/hunt-team";
import { estimateSupplies, type SupplyPlan } from "@/lib/hunt-supplies";

const fields = [
  ["minutes", "计划时长（分钟）"], ["hp", "每瓶实回 HP（点）"],
  ["mp", "每瓶实回 MP（点）"], ["reserve", "额外预留（%）"],
] as const;
const columns = [
  ["hp", "HP", "瓶"], ["mp", "MP", "瓶"], ["potions", "药食库存参考", "份"], ["ammo", "弹药", "发"],
] as const;

export default function HuntSupplies({ view, plan, setPlan }: {
  view: HuntTeamView; plan: SupplyPlan; setPlan: (plan: SupplyPlan) => void;
}) {
  const { inputs, rows, totals } = estimateSupplies(view.summary?.members ?? [], plan);
  const names = new Map(view.members.map(member => [member.role, member.name]));

  return <section className="hunt-supplies" aria-label="补给估算">
    <h2>补给估算</h2>
    <p>按所选时段的下降速度估算。请把示例恢复量改为每瓶实际能补回的点数。</p>
    <div className="supply-fields">
      {fields.map(([key, label]) => <label key={key}>{label}
        <input type="number" inputMode="numeric" min={key === "reserve" ? 0 : 1} step={1}
          value={plan[key]} aria-invalid={inputs[key] === null}
          onChange={event => setPlan({ ...plan, [key]: event.target.value })} />
        {inputs[key] === null && <span>{key === "reserve" ? "请输入非负整数" : "请输入正整数"}</span>}
      </label>)}
    </div>
    {rows.length ? <>
      <div className="supply-line supply-total" aria-live="polite">
        <strong>预计携带</strong>
        {columns.map(([key, label, unit]) => {
          const { covered, count } = totals[key];
          return <div key={key} data-kind={key}>{label} <b>{count === null ? "—" : `${count} ${unit}`}</b>
            <small>计入 {covered}/{rows.length} 人</small>
          </div>;
        })}
      </div>
      {rows.map(row => <div className="supply-line" key={row.role}>
        <strong>{names.get(row.role) || row.role}</strong>
        {columns.map(([key, label, unit]) => {
          const item = row[key];
          return <div key={key} data-kind={key}>
            <span>{label} </span>{item?.count == null ? "—" : `${item.count} ${unit}`}
            <small>{item ? `降 ${item.value} ${unit === "瓶" ? "点" : unit} · ${Math.floor(item.coveredMs / 1000)} 秒` : "暂无数据"}</small>
          </div>;
        })}
      </div>)}
    </> : <p>所选时段暂无成员数据。</p>}
    <p>各项有效观察不足 60 秒或缺数据时不计入。含预留，按人向上取整再合计。恢复可能抵消部分下降，实际需求可能更高。</p>
    <p>弹药和药食按库存下降估算，补入和丢弃都会影响结果。药食库存仅作参考，请勿与 HP、MP 瓶数相加。</p>
  </section>;
}
