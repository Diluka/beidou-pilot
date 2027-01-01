import { useState } from "react";
import { gachaPools } from "@/lib/quick-actions";
import type { JobSnapshot } from "@/lib/jobs";

type Props = {
  disabledReason?: string;
  running: boolean;
  result: Pick<JobSnapshot, "status" | "finishedAt" | "resultMessage" | "errorCode"> | null;
  run: (count: number, pool: number) => void;
};

export default function GachaForm({ disabledReason, running, result, run }: Props) {
  const [count, setCount] = useState("1");
  const [pool, setPool] = useState(1);
  const valid = /^(?:[1-9]\d?|100)$/.test(count);
  const disabled = !!disabledReason || running;
  const stopped = result?.status === "failed" || result?.status === "unknown" || result?.status === "partial";
  return <form className="tab-actions" onSubmit={event => {
    event.preventDefault();
    if (valid && !disabled) run(Number(count), pool);
  }}>
    <div className="preference-fields">
      <label className="field-label">抽奖地点
        <select value={pool} disabled={disabled} onChange={event => setPool(Number(event.target.value))}>
          {gachaPools.map((name, index) => <option key={name} value={index + 1}>{name}</option>)}
        </select>
      </label>
      <label className="field-label">抽奖次数（1～100）
        <input type="number" min={1} max={100} step={1} inputMode="numeric" required value={count}
          disabled={disabled} onChange={event => setCount(event.target.value)} aria-invalid={!valid} />
      </label>
    </div>
    <p className="hint">每次消耗 1 张高级快乐百宝券。券用完或背包空间不足时停止，不触发清包。</p>
    {!valid && <p className="hint warning" role="alert">请输入 1 到 100 的整数。</p>}
    {!running && disabledReason && <p className="hint warning" role="status">{disabledReason}</p>}
    <button className="primary" disabled={disabled || !valid}>
      {running ? "正在抽奖…" : valid ? `开始抽奖 · ${count} 次` : "开始抽奖"}
    </button>
    {running ? <p className="hint" role="status">{result?.status === "running" && result.resultMessage || "正在等待本批用券回执。"}</p>
      : result?.resultMessage && <div className={`draw-receipt ${result.status}`} role={stopped ? "alert" : "status"}>
        <strong>{result.status === "unknown" ? "抽奖结果未确认" : stopped ? "抽奖已停止" : "上次抽奖"}</strong>
        {result.finishedAt && <time dateTime={result.finishedAt}>{new Date(result.finishedAt).toLocaleString("zh-CN")}</time>}
        <p>{result.resultMessage}</p>
        {result.errorCode && <code>{result.errorCode}</code>}
      </div>}
  </form>;
}
