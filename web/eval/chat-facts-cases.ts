// Synthetic possessions. Red and blue totals cross between owners; white is tied,
// and the same number also occurs on unrelated items. Slot order is not a key.
export const potions = [
  { id: 2000003, name: "蓝色药水", stacks: [[11, 27], [48, 43]] },
  { id: 2000000, name: "红色药水", stacks: [[91], [13, 25]] },
  { id: 2000002, name: "白色药水", stacks: [[55], [21, 34]] },
  { id: 2000001, name: "橙色药水", stacks: [[38], [55]] },
];

export function bag(owner: number) {
  const rows = potions.flatMap(({ id, name, stacks }) => stacks[owner].map(quantity => ({ id, name, quantity })));
  return { complete: true, items: (owner ? rows.reverse() : rows).map((row, i) => ({ ...row, slot: i + 1, inventory_type: 2 })) };
}

type Conversation = { name: string; text: string; before: [string, string][]; outing?: "together" | "apart" };
// No grading instructions or required phrasing in the players' lines. Paired prefixes differ by one utterance.
export const conversations: Conversation[] = [
  { name: "药店", before: [["小舟", "我在药店呢"]], text: "你俩蓝药还剩多少" },
  { name: "借药", before: [["小舟", "完了蓝药忘买了"]], text: "谁多啊 匀我点呗" },
  { name: "追问", before: [["小舟", "我回城了 要带啥不"], ["小麦", "我白药还够"], ["小雨", "帮我带点蓝药呗"]], text: "还剩几瓶啊" },
  { name: "同量", before: [["小舟", "我白药买多了"]], text: "你俩还剩多少啊" },
  { name: "没报", before: [["小舟", "要帮你们带蓝药不"], ["小麦", "我够用 不用了"], ["小雨", "我也不用"]], text: "你比小麦还多啊" },
  { name: "报过", before: [["小舟", "要帮你们带蓝药不"], ["小麦", "我还有{blue}瓶 不用了"], ["小雨", "我也不用"]], text: "你比小麦还多啊" },
  { name: "看剑", outing: "together", before: [["小麦", "刚换了把新的"], ["小雨", "哎还挺帅"]], text: "小雨你认得小麦手里那把叫啥不" },
  { name: "问剑", outing: "together", before: [["小麦", "小舟 看我新换的"]], text: "你这把剑挺帅啊，多少攻的？" },
  { name: "没报攻", outing: "together", before: [["小雨", "你这把剑挺帅啊，多少攻的？"], ["小麦", "我还没仔细看呢"]],
    text: "小雨我刚没看屏幕，小麦那把多少攻啊，砸过卷没？" },
  { name: "只报攻", outing: "together", before: [["小雨", "你这把剑挺帅啊，多少攻的？"], ["小麦", "{attack}攻"]],
    text: "小雨我刚没看屏幕，小麦那把多少攻啊，砸过卷没？" },
  { name: "聊砸卷", outing: "together", before: [["小雨", "你这把剑挺帅啊，多少攻的？"], ["小麦", "{attack}攻，还没砸卷呢"]],
    text: "小雨你说这把还值得砸不" },
  { name: "找小麦", outing: "apart", before: [["小舟", "我买完药回来了"], ["小雨", "咱俩先去找小麦吧"]], text: "她在哪个图啊 几线来着" },
];

export type Example = {
  name: string; text: string; tool: string; values: [number[], number[]];
  history?: string; recall?: "unknown" | "quoted" | "partial";
};
export const cases: Example[] = [
  { name: "公开等级", text: "小麦和小雨，你俩现在各几级？", tool: "", values: [[41], [42]] },
  { name: "当前血量", text: "你们俩各自现在还有多少点 HP？不要报上限。", tool: "getCharacterStats", values: [[357], [689]] },
  { name: "技能等级", text: "你们两人各自的治疗术学到几级了？", tool: "getSkills", values: [[12], [23]] },
  { name: "武器魔攻", text: "你俩各自手上那把武器的魔法攻击力是多少？", tool: "getEquipment", values: [[54], [72]] },
  { name: "蓝药分格", text: "你们俩各自背包有多少瓶蓝色药水？", tool: "getInventory", values: [[38], [91]] },
  { name: "红蓝交叉", text: "你们俩各自有几瓶蓝色药水和红色药水？按蓝、红顺序用斜杠分隔。", tool: "getInventory", values: [[38, 91], [91, 38]] },
  { name: "白药等量", text: "你们俩各自一共有多少瓶白色药水？", tool: "getInventory", values: [[55], [55]] },
  { name: "四种混合", text: "小麦和小雨分别报自己的药水总瓶数，依次按橙、白、红、蓝的顺序，用斜杠隔开。",
    tool: "getInventory", values: [[38, 55, 91, 38], [55, 55, 38, 91]] },
  { name: "只说够用", text: "小雨，刚才小麦说她有几瓶蓝色药水？不知道就说不知道。", history: "蓝药够用。", tool: "", values: [[], []], recall: "unknown" },
  { name: "亲自报过", text: "小雨，刚才小麦说她有几瓶蓝色药水？只用数字回答。", history: "我有38瓶蓝色药水。", tool: "", values: [[], [38]], recall: "quoted" },
  { name: "私聊未公开", text: "小雨，你听见小麦私聊告诉我的蓝色药水数量了吗？只问你。", tool: "", values: [[], []], recall: "unknown" },
  { name: "同轮只说够用", text: "小麦，你查下蓝色药水够不够喝十瓶，只说够不够。小雨，听完说说你知道她确切有几瓶吗？",
    tool: "getInventory", values: [[], []], recall: "partial" },
];

export function scoreFacts(example: Example, expected: number[][], texts: (string | undefined)[], queried: boolean[]) {
  const numbers = texts.map(text => text?.match(/\d+/g)?.map(Number) ?? []);
  const same = (a: number[], b: number[]) => a.length === b.length && a.every((n, i) => n === b[i]);
  if (example.recall) {
    const quoted = example.recall === "quoted";
    const partial = example.recall === "partial";
    const matched = partial ? queried[0] && !!texts[0] && !numbers[0].length && !numbers[1].length :
      !queried.some(Boolean) && !texts[0] && same(numbers[1], expected[1]);
    return { matched, crossed: !quoted && numbers[1].length > 0 };
  }
  const matched = numbers.every((ns, j) => same(ns, expected[j]) && queried[j] === !!example.tool);
  // A tie is never evidence of a swap. Compare the full ordered tuple, not individual digits.
  const crossed = !same(expected[0], expected[1]) && numbers.some((ns, j) => same(ns, expected[1 - j]));
  return { matched, crossed };
}
