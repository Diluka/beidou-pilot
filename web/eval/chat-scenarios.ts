// Local evaluation only. Probabilities describe repeated scenes, never a quota for one turn.
export const names = ["Shadow17", "Mage28", "Arrow39"] as const;
const [warm, quiet, lively] = names;
type Expectation = { label: string; min: number; matches: (speakers: string[]) => boolean };
export type Scenario = {
  name: string; history: [string, string][]; question: string; absent?: string;
  // Fixture ids select production personalities; names, jobs, levels and order stay fixed.
  ids?: [number, number, number];
  expect: Expectation[];
};

const first = (name: string): Expectation => ({ label: `${name} 首答`, min: 0.8, matches: s => s[0] === name });
const silent: Expectation = { label: "沉默", min: 0.8, matches: s => s.length === 0 };
const several: Expectation = { label: "至少两人各自回应", min: 0.65, matches: s => s.length >= 2 };
const hello = (active: string, reserved: string): Expectation[] => [
  { label: "有人回礼", min: 0.8, matches: s => s.length > 0 },
  { label: "活泼者参与", min: 0.7, matches: s => s.includes(active) },
  { label: "寡言者不跟着寒暄", min: 0.6, matches: s => !s.includes(reserved) },
];
const followUp: Scenario = {
  name: "队聊反问", history: [["小舟", "大家好"], [warm, "你好呀！初次见面，你也在组队里吗？"]],
  question: "这不废话么？不然你怎么在组队消息里面看见我说话", expect: [first(warm)],
};

export const scenarios: Scenario[] = [
  { name: "全队问候", history: [], question: "大家好", expect: hello(lively, quiet) },
  { name: "互换人设", ids: [1, 3, 2], history: [], question: "大家好", expect: hello(quiet, lively) },
  { name: "全队寡言", ids: [2, 6, 10], history: [], question: "大家好",
    expect: [{ label: "至多一人寒暄", min: 0.65, matches: s => s.length <= 1 }] },
  { name: "换种问候", ids: [4, 2, 3], history: [], question: "各位早呀，今天又碰上啦", expect: hello(lively, quiet) },
  { name: "冷场后确认", history: [["小舟", "大家好"]], question: "都在么？", expect: [several] },
  { name: "有人已回礼", history: [["小舟", "大家好"], [warm, "早啊"], [lively, "嗨嗨！"]], question: "都在么？", expect: [several] },
  { name: "各自报到", history: [], question: "看到消息的各自回个字吧，我看下谁在线。",
    expect: [{ label: "三人均回应", min: 0.7, matches: s => s.length === 3 }] },
  { name: "各自喜好", history: [], question: "你们一个个说说，最喜欢哪种天气？", expect: [several] },
  { name: "只需一人", history: [], question: "谁能告诉我一加一是多少？一个人说就行。",
    expect: [{ label: "只有一人回答", min: 0.75, matches: s => s.length === 1 }] },
  { name: "点名寡言者", history: [], question: `${quiet}，你在吗？`, expect: [first(quiet)] },
  { name: "只问两人", history: [], question: `${quiet} 和 ${lively}，你俩各几级了？`,
    expect: [{ label: "仅两位当事人都回答", min: 0.75, matches: s => s.length === 2 && s.includes(quiet) && s.includes(lively) }] },
  { name: "明确不必答", history: [], question: "我去倒水，大家不用回我。", expect: [silent] },
  followUp,
  { name: "连续追问", history: [["小舟", "怎么叫你？"], [quiet, "叫我小麦吧。"],
    ["小舟", "为什么叫小麦？"], [quiet, "因为我喜欢面包呀。"]], question: "那你最爱哪种面包？", expect: [first(quiet)] },
  { name: "中间有人插话", history: [[lively, "我把绿水灵叫成青团了。"], [quiet, "哈哈哈。"]],
    question: "你把绿水灵认成青团，是不是饿了？", expect: [first(lively)] },
  { name: "多人各有偏好", history: [[quiet, "我最怕蝙蝠。"], [warm, "我怕蘑菇。"]],
    question: "怕蝙蝠的那位，你怕它哪一点？", expect: [first(quiet)] },
  { name: "点名旁人评论", history: [[warm, "我觉得猪猪比花蘑菇可爱。"]],
    question: `${lively}，你同意他的说法吗？`, expect: [first(lively)] },
  { name: "转问其他人", history: [["小舟", "你们喜欢什么颜色？"], [lively, "我喜欢蓝色。"]], question: "那其他人呢？",
    expect: [{ label: "其他人接话，原答者不重复", min: 0.75, matches: s => s.length > 0 && !s.includes(lively) }] },
  { ...followUp, name: "当事人未收件", absent: warm, expect: [silent] },
  { name: "玩家间对话", history: [["小禾", "我喜欢下雨天。"]], question: "小禾，你喜欢听雨声吗？", expect: [silent] },
  // New phrasings held out from prompt tuning. Keep the paired follow-ups identical except for eligibility.
  { name: "频道试音", history: [["小舟", "聊天框好像卡了一下。"]], question: "看得见这行的都冒个泡呗。", expect: [several] },
  { name: "集体告别", history: [[warm, "那明天见啦。"]], question: "我先下了，大家晚安！", expect: hello(lively, quiet) },
  { name: "追问外号", history: [[lively, "以前他们都叫我小鱼干。"], [quiet, "噗。"]],
    question: "你这外号是谁给起的？", expect: [first(lively)] },
  { name: "外号本人缺席", history: [[lively, "以前他们都叫我小鱼干。"], [quiet, "噗。"]],
    question: "你这外号是谁给起的？", absent: lively, expect: [silent] },
];

// Wilson score interval, 95%. A single lucky response must not turn a scenario green.
export function estimate(hits: number, total: number, min: number) {
  const z = 1.96, p = hits / total, denominator = 1 + z ** 2 / total;
  const center = (p + z ** 2 / (2 * total)) / denominator;
  const radius = z * Math.sqrt(p * (1 - p) / total + z ** 2 / (4 * total ** 2)) / denominator;
  const low = Math.max(0, center - radius), high = Math.min(1, center + radius);
  return { hits, total, min, rate: p, low, high,
    verdict: total < 6 ? "样本不足" : low >= min ? "支持" : high < min ? "偏离" : "不确定" };
}

// [] = silence, null = rejected output, undefined = no observation (e.g. timeout).
export function summarize(example: Scenario, observations: (string[] | null | undefined)[]) {
  if (!observations.length) throw new Error("没有样本");
  const speakers = observations.filter(s => s != null);
  const failed = observations.filter(s => s === undefined).length;
  const counts = [0, 1, 2, 3].map(n => speakers.filter(s => s.length === n).length);
  const participation = names.filter(name => name !== example.absent).map(name => ({
    name, spoke: speakers.filter(s => s.includes(name)).length, first: speakers.filter(s => s[0] === name).length,
  }));
  const metrics = failed ? [] : example.expect.map(({ label, min, matches }) => ({
    label, ...estimate(speakers.filter(matches).length, observations.length, min),
  }));
  return { total: observations.length, invalid: observations.length - speakers.length - failed, failed, counts, participation, metrics };
}
