import { useState } from "react";
import { gachaPools } from "@/lib/quick-actions";

type Props = {
  disabled: boolean;
  running: boolean;
  result?: string;
  run: (count: number, pool: number) => void;
};

export default function GachaForm({ disabled, running, result, run }: Props) {
  const [count, setCount] = useState("1");
  const [pool, setPool] = useState(1);
  const valid = /^(?:[1-9]\d?|100)$/.test(count);
  return <form className="tab-actions" onSubmit={event => {
    event.preventDefault();
    if (valid && !disabled && !running) run(Number(count), pool);
  }}>
    <div className="preference-fields">
      <label className="field-label">抽奖地点
        <select value={pool} disabled={disabled || running} onChange={event => setPool(Number(event.target.value))}>
          {gachaPools.map((name, index) => <option key={name} value={index + 1}>{name}</option>)}
        </select>
      </label>
      <label className="field-label">抽奖次数（1～100）
        <input type="number" min={1} max={100} step={1} inputMode="numeric" required value={count}
          disabled={disabled || running} onChange={event => setCount(event.target.value)} aria-invalid={!valid} />
      </label>
    </div>
    <p className="hint">每次消耗 1 张高级快乐百宝券。券用完或背包空间不足时停止，不触发清包。</p>
    {!valid && <p className="hint warning" role="alert">请输入 1 到 100 的整数。</p>}
    <button className="primary" disabled={disabled || running || !valid}>
      {running ? "正在抽奖…" : valid ? `开始抽奖 · ${count} 次` : "开始抽奖"}
    </button>
    {result && <p className="hint" role="status">{result}</p>}
  </form>;
}
