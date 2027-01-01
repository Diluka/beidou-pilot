export const phases = { fight: "战斗", travel: "移动", wait: "等待", paused: "暂停", unknown: "未知" };
export const status = { recent: "近期有样本", stale: "样本已过期", ended: "已结束" };
export const clock = new Intl.DateTimeFormat("zh-CN", {
  month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false,
});

export function amount(value: number | null) {
  return value === null || !Number.isFinite(value) ? "—" : value.toLocaleString("zh-CN", { maximumFractionDigits: 2 });
}

export function percent(value: number | null) {
  return value === null || !Number.isFinite(value) ? "—" : `${amount(value * 100)}%`;
}

export function duration(ms: number) {
  const seconds = `${(ms % 60000 / 1000).toLocaleString("zh-CN")} 秒`;
  return ms < 60000 ? seconds : `${Math.floor(ms / 60000)} 分 ${seconds}`;
}
