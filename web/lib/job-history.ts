import { mkdirSync } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import type { JobSnapshot } from "./jobs.ts";
import { gachaPools, gachaSummary } from "./quick-actions.ts";

const labels = {
  open: "启动", close: "退出", build: "构建", rebuild: "重启", cli: "CLI", click: "画面点击", bot: "机器人指令",
  move: "移动", combat: "战斗", hunt: "狩猎", supply: "补给", gacha: "抽奖", revive: "复活", idle: "停止", "bot-start": "启动主控",
  "party-invite": "邀请入队", "party-leave": "退队", "party-disband": "解散队伍",
};

const errors: Record<string, string> = {
  input_busy: "主控会话已变化或输入被占用，请核对主控状态。",
  remote_active: "旧版主控因近期远控输入中止了操作。请更新客户端。",
  remote_input_active: "旧版客户端因近期远控输入未接管窗口。请更新客户端。",
  remote_input_unknown: "旧版客户端未能读取远控状态。请更新客户端。",
  window_blocked: "对话或商店窗口尚未关闭。",
  dialog_open: "当前 NPC 对话尚未结束。", shop_open: "当前商店尚未关闭。",
  character_unavailable: "无法确认角色状态，请核对角色是否已入图且存活。",
  character_dead: "角色已死亡，请先复活。",
  character_changed: "当前角色与指令指定的角色不一致，请核对工作台。",
  session_changed: "主控会话已更换，请刷新角色状态。",
  bridge_identity_changed: "客户端运行实例已变化，请刷新角色状态。",
  mailbox_missing: "主控收件目录不可用，请检查工作台目录。",
  mailbox_full: "主控收件队列已满，请等待已有指令处理完毕。",
  world_unavailable: "当前地图未就绪，请等待角色入图。",
  management_disabled: "对应托管权限未开启，请检查角色的托管设置。",
  revive_disabled: "角色未开启复活托管。", restock_disabled: "角色未开启补给托管。",
  party_disabled: "角色未开启组队与跟随。", travel_disabled: "角色未开启跨图移动。",
  supply_catalog_unavailable: "补给目录不可用，请检查客户端和店铺索引。",
  kpq_exit_forbidden: "废都组队任务进行中，请先完成或退出任务。",
  lpq_exit_forbidden: "时空裂缝中，请先完成或退出任务。",
  expired: "指令等待过久，已过期。请检查主控是否就绪。",
  scene_changed: "操作过程中已换图，请核对当前位置。",
  identity_changed: "角色或客户端已变化，请核对当前工作台。",
  handoff_scene_changed: "交接期间角色或场景已变化，请核对当前角色和地图。",
  inventory_unavailable: "无法读取完整背包，请检查背包和客户端状态。",
  inventory_changed: "背包发生变化或正在拖动物品，请核对库存。",
  inventory_dragged: "物品仍挂在鼠标上，请放回原格。",
  inventory_focus_changed: "背包已失去焦点，请关闭遮挡背包的窗口。",
  inventory_layout_unverified: "未识别背包布局，请收起展开的背包并核对客户端版本。",
  inventory_key_changed: "背包快捷键已更改，请将背包键恢复为 I。",
  inventory_tab_not_confirmed: "未能切换到指定背包栏，请检查背包窗口。",
  inventory_slot_not_visible: "目标格不在当前页，请检查背包栏和滚动位置。",
  stale_bridge_state: "客户端画面状态已过期，请核对当前游戏画面。",
  win32_input_not_confirmed: "未确认游戏窗口收到输入，请核对游戏画面。",
  game_focus_blocked: "未能恢复游戏焦点，请核对当前窗口。",
  ui_blocked: "无法恢复游戏焦点，请移开遮挡游戏画面的窗口。",
  ui_control_missing: "未能定位操作按钮，请检查游戏窗口。",
  ui_target_outside: "操作位置不在当前窗口内，请检查游戏画面。",
  ui_title_occluded: "背包被其他窗口遮挡，请先移开遮挡窗口。",
  ui_activation_failed: "无法激活背包窗口，请核对游戏画面。",
  ui_unavailable: "暂时无法定位游戏窗口，请核对游戏画面。",
  inventory_toggle_unconfirmed: "未确认背包是否打开或关闭，请核对游戏画面及库存，不要重复提交。",
  hotkey_bind_not_confirmed: "未确认快捷键绑定，请核对快捷栏和鼠标上是否还挂着物品。",
  equip_not_confirmed: "没有在装备栏确认已穿上该物品，请检查穿戴条件。",
  cashshop_modal_not_confirmed: "购买确认窗未出现，未继续付款。请检查商城窗口。",
  cashshop_purchase_not_confirmed: "付款结果未确认，请先核对点券和物品，不要重复购买。",
  manual_offer_changed: "指导书兑换份数或奖励与预期不符，未确认兑换。",
  manual_mismatch: "扣书与奖励增量不符，请核对库存和余额，不要重复兑换。",
  win32_key_release_unconfirmed: "按键释放未确认，请先检查客户端输入状态。",
  gacha_menu_missing: "使用百宝券后没有出现地点选择窗口，请检查游戏画面。",
  gacha_menu_changed: "选择地点前抽奖窗口已变化，请核对游戏画面。",
  gacha_layout_changed: "未识别百宝券地点按钮，请核对抽奖窗口和客户端版本。",
  gacha_inventory_changed: "这批抽奖期间券数发生变化，请核对现金栏。",
  gacha_expired: "本批抽奖已超时，不再使用下一张券。请核对已抽次数。",
  gacha_handoff_invalid: "抽奖交接与当前角色或地点不符，请核对工作台和主控状态。",
  gacha_not_dispatched: "交接中断，本张券未使用。请核对本批已抽次数。",
  gacha_unconfirmed: "用券结果未确认，请核对现金栏和奖品，不要重复抽奖。",
  agent_maintenance_unavailable: "当前主控无法接收维护指令，请核对主控状态。",
  executor_missing: "未找到任务执行器，请核对机器人主控和当前目标。",
  target_changed: "目标已变化，没有停止其他请求。", target_not_found: "未找到目标，请刷新后重选。",
  map_changed: "当前地图已变化，请刷新后重选。", map_unavailable: "当前地图无法确认。",
  party_changed: "队伍或场景已变化，请刷新。", party_blocked: "当前不满足队伍操作条件。",
  party_rejected: "客户端拒绝队伍操作。", hunt_disabled: "托管设置已关闭狩猎。",
  lifecycle_busy: "工作台正在启停。", client_not_running: "客户端尚未运行。",
  client_service_unavailable: "未连接到本轮客户端服务，请核对运行状态及镜像版本。",
  skill_range_unverified: "未能核实当前技能的攻击范围。",
  build_command_failed: "镜像准备失败。", bot_autostart_failed: "角色已入图，机器人自动启动未确认。",
  command_failed: "未识别失败原因，请查看作业输出或运行日志中的机器人事件。", history_write_failed: "结果保存失败，请核对当前状态，不要重发。",
  timeout: "等待超时，请核对当前状态，不要直接重发。", console_restarted: "控制台重启，结果未确认，请勿重发。",
};
const requestPattern = /^[a-f0-9]{32}$/;

// 日志、命令行、自由文本标签和 CLI 的诊断信息只供当前进程的 Web 详情查看。
export function publicJob(job: JobSnapshot): Omit<JobSnapshot, "output"> {
  const { id, role, source, action, status, exitCode, createdAt, startedAt, finishedAt, targetJobId,
    requestId, huntRequestId, runId, supplyStatus, gacha, blockedStep, noActiveManager, moveAccepted } = job;
  let { gachaStop } = job;
  const category = action === "bot" && job.label.match(/机器人 (follow|status|kpq|lpq)$/)?.[1];
  const label = category ? `机器人 ${category}` : labels[action];
  const errorCode = job.errorCode && (Object.hasOwn(errors, job.errorCode) ||
    /^(?:(move|idle|combat|hunt|revive|supply|bot)_not_confirmed|action_unknown|party_unknown|open_timeout|superseded|cancelled)$/.test(job.errorCode))
    ? job.errorCode : status === "unknown" ? "unconfirmed" : status === "failed" ? "command_failed" : undefined;
  let resultMessage = gacha && (status === "succeeded" || status === "partial") ? gachaSummary(gacha) : (errorCode && errors[errorCode]) || {
    queued: undefined, running: undefined, deferred: "指令已排队，尚未确认执行，请勿重复提交。",
    accepted: "已受理，请查看实时状态。", partial: "补给部分完成，请核对库存。",
    cancelled: "已取消。", superseded: "已被更新的指令替换。", failed: "操作失败，请核对角色状态。",
    unknown: "结果未确认，请核对角色状态，不要直接重发。",
    succeeded: action === "party-invite" ? "邀请已发出，是否加入以队伍成员为准。" :
      action === "cli" || action === "click" ? "命令已执行，请另行确认游戏效果。" : "操作已完成。",
  }[status];
  if (errorCode === "executor_missing") resultMessage = `${label}未完成。${resultMessage}`;
  if (blockedStep && resultMessage) resultMessage = `阻断步骤：${blockedStep.name}（尝试 ${blockedStep.attempts} 次）。${resultMessage}`;
  if (gachaStop && resultMessage) {
    const { pool, requested, drawn, lastConfirmedTickets } = gachaStop;
    const progress = drawn === undefined ? `请求 ${requested} 次` : `已确认 ${drawn}/${requested} 次`;
    const tickets = lastConfirmedTickets === undefined ? "" : `，上次核实余券 ${lastConfirmedTickets} 张`;
    const pending = gachaStop.unidentified ? `其中 ${gachaStop.unidentified} 次已扣券，奖品待核对。` : "";
    if (gachaStop.workflow) {
      const { step, attempts, reason } = gachaStop.workflow;
      const cause = reason && Object.hasOwn(errors, reason) ? reason : undefined;
      gachaStop = { ...gachaStop, workflow: { step, attempts, reason: cause } };
      resultMessage = `阻断步骤：${step}（尝试 ${attempts} 次）。` +
        (cause && cause !== errorCode ? errors[cause] : "") + resultMessage;
    }
    resultMessage = `${gachaPools[pool - 1]} · ${progress}${tickets}。${pending}${resultMessage}`;
  }
  return { id, role, source, action, status, label, exitCode, createdAt, startedAt, finishedAt, targetJobId,
    resumedHunt: job.resumedHunt, botStatus: job.botStatus,
    requestId: requestId && requestPattern.test(requestId) ? requestId : undefined,
    huntRequestId: huntRequestId && requestPattern.test(huntRequestId) ? huntRequestId : undefined,
    runId: runId && /^[A-Za-z0-9][\w.-]{0,127}$/.test(runId) ? runId : undefined,
    supplyStatus, gacha, gachaStop, blockedStep, noActiveManager, moveAccepted, errorCode, resultMessage };
}

export function openHistory() {
  const jobs = new Map<string, JobSnapshot>();
  const session = process.env.BEIDOU_WEB_SESSION_FILE?.trim();
  if (!session) return { jobs };
  const directory = path.dirname(session);
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const db = new DatabaseSync(path.join(directory, "jobs.sqlite"), { timeout: 500 });
  // 单进程、至多 100 项：一次替换整个摘要，停止回执和被取消的作业一起提交。
  db.exec("CREATE TABLE IF NOT EXISTS history (id INTEGER PRIMARY KEY CHECK(id=1), body TEXT NOT NULL)");
  const row = db.prepare("SELECT body FROM history WHERE id=1").get();
  if (row) {
    const summaries: Omit<JobSnapshot, "output">[] = JSON.parse(String(row.body));
    for (const summary of summaries) {
      if (summary.status === "queued" || summary.status === "running") {
        summary.status = "unknown";
        summary.errorCode = "console_restarted";
        summary.resultMessage = errors.console_restarted;
      }
      jobs.set(summary.id, { ...summary, output: "" });
    }
  }
  const update = db.prepare("INSERT OR REPLACE INTO history VALUES (1, ?)");
  return { jobs, save: (entries: JobSnapshot[]) => update.run(JSON.stringify(entries.map(publicJob))) };
}
