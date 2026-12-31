import type { FleetStore } from "../fleet/store.ts";
import type { ChatCall, Scene } from "./chat-log-view.ts";

const submissions = {
  web_submitted: "已写入原收件角色的回复槽",
  web_revoked: "原收件槽已失效或被复用",
  web_lease: "主控租约已过期",
  web_text: "台词格式或长度不符合发送要求",
  web_heartbeat: "主控心跳缺失、过期或无效",
  web_changed: "收件已过期，或角色、队伍、聊天开关已变化",
  web_occupied: "聊天槽已有新请求或未读回复",
  web_write_failed: "读取心跳或写入回复槽失败",
};
export type Submission = keyof typeof submissions;

const discarded = {
  web_disabled: "回执到达时聊天已停用",
  web_identity: "回执的主控会话或角色不匹配",
  web_before_lease: "回执早于本次主控租约",
  web_expired: "回执已过期",
  web_future: "回执时间晚于本次轮询时间",
  web_invalid: "回执字段或格式不符合要求",
  web_party: "回执的队伍或代次不匹配",
  web_duplicate: "回执消息编号重复",
  web_source: "回执来源不是导演",
  web_conversation: "回执与原主控、角色或对话不匹配",
  web_late: "确认超时后才收到匹配回执，未补计",
};
export type ReceiptIssue = keyof typeof discarded;

// Local files are diagnostic input, never proof of dispatch. Only expose known codes and numbers.
const client = {
  lua_read: "已读取回复槽",
  lua_matched: "原收件编号匹配",
  lua_validated: "台词校验通过",
  lua_queued: "发送接口已受理",
  lua_receipt: "已取到原生实发记录",
  lua_published: "已将回执写入聊天槽",
  lua_removed: "主控清理了尚在槽中的回执",
  lua_read_failed: "读取回复槽失败",
  lua_id_mismatch: "槽内回复编号与原收件不符",
  lua_invalid_reply: "回复格式无效",
  lua_party_signal: "台词与队伍协作信号冲突",
  lua_chat_queue_full: "发送队列已满",
  lua_chat_encoding: "台词或目标无法转换为游戏编码",
  lua_chat_too_long: "台词超过游戏字节限制",
  lua_invalid_target: "私聊目标无效",
  lua_invalid_text: "台词格式无效",
  lua_invalid_options: "发送参数无效",
  lua_outside_main: "不在主控执行期间",
  lua_queue_rejected: "发送接口拒绝入队",
  lua_party_changed: "队伍或代次已变化",
  lua_future: "回执时间晚于主控本轮时间上界",
  lua_expired: "消息已过期",
  lua_session_changed: "主控会话或角色已变化",
  lua_lease_invalid: "导演租约失效",
  lua_unavailable: "聊天或角色状态不可用",
  lua_slots_full: "回执发布失败：没有空闲槽位",
  lua_write_failed: "回执文件写入或发布失败",
  lua_batch_stopped: "前一条发布失败，本批停止回传",
  native_queued: "已进入原生发送队列",
  native_full: "原生发送队列已满",
  native_sent: "已交给游戏客户端发送例程",
  native_party_changed: "出队时队伍代次变化，已丢弃",
  native_failed: "未能交给游戏客户端发送例程",
};

export const traceLabels = {
  ...submissions, ...client, ...discarded,
  web_confirmed: "已匹配本端实发回执",
  web_timeout: "等待 20 秒未匹配到实发回执，不重发",
};
export type TraceStep = { at: number; code: keyof typeof traceLabels; slot?: number; depth?: number };

function clientCode(value: string): value is keyof typeof client {
  return Object.hasOwn(client, value);
}

export function withClientTrace(store: FleetStore, call: ChatCall, bot: string, sessionId: string, channel: Scene["channel"]) {
  if (!call.trace || !call.replyTo || call.submittedAt === undefined) return call;
  const lua: TraceStep[] = [], native: TraceStep[] = [];
  const { files, incomplete } = store.chatTraces(bot);
  for (const { source, content } of files) {
    // Ignore a possibly unfinished last line while the client appends.
    for (const line of content.split(/\r?\n/).slice(0, -1)) {
      if (!line.includes(call.replyTo)) continue;
      const [stamp, session, id, room, code, count, extra] = line.split(" ");
      if (id !== call.replyTo || session !== sessionId || room !== channel || extra !== undefined ||
          !/^\d{13}$/.test(stamp) || !clientCode(code) || !code.startsWith(`${source}_`) || !/^\d{1,2}$/.test(count)) continue;
      const at = Number(stamp), value = Number(count);
      if (source === "lua" && value <= 8 && lua.length < 24) lua.push({ at, code, slot: value || undefined });
      if (source === "native" && value <= 64 && native.length < 8) native.push({ at, code, depth: value });
    }
  }
  // Lua has whole-second precision. Show the pipeline, not guessed sub-second ordering across clocks.
  const receipt = lua.findIndex(step => step.code === "lua_receipt");
  lua.splice(receipt < 0 ? lua.length : receipt, 0, ...native);
  const [submitted, ...outcomes] = call.trace;
  return { ...call, trace: [submitted, ...lua, ...outcomes], traceIncomplete: incomplete };
}
