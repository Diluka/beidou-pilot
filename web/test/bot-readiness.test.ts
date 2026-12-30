import assert from "node:assert/strict";
import test from "node:test";
import { botCommandAvailability, controllerStatus, nativeSampleStale, parseBotctlReadiness } from "../lib/bot-readiness.ts";

test("botctl ready 响应在边界转换为 Web 合同", () => {
  assert.deepEqual(parseBotctlReadiness({ ready: true, reason: null }), { ready: true, reason: null });
  assert.deepEqual(parseBotctlReadiness({ ready: false, reason: "尚无可确认消费者" }), {
    ready: false,
    reason: "尚无可确认消费者",
  });
  assert.throws(() => parseBotctlReadiness({ ready: null, reason: "未知" }), /格式无效/);
  assert.throws(() => parseBotctlReadiness({ ready: true, reason: null, extra: true }), /格式无效/);
});

test("机器人未就绪和未知时快捷邮箱保持禁用并显示原因", () => {
  assert.deepEqual(botCommandAvailability({ ready: false, reason: "启动失败" }), {
    enabled: false,
    message: "机器人未就绪：启动失败",
    warning: true,
  });
  assert.deepEqual(botCommandAvailability({ ready: null, reason: "就绪查询失败" }), {
    enabled: false,
    message: "机器人就绪状态未知：就绪查询失败",
    warning: true,
  });
  assert.equal(botCommandAvailability(null).enabled, false);
});

test("交接中可收件不表示就绪，旧版就绪结果仍可发令", () => {
  const bot = parseBotctlReadiness({ ready: false, can_receive: true, reason: "handoff" });
  assert.deepEqual(bot, { ready: false, canReceive: true, reason: "handoff" });
  assert.match(controllerStatus(bot), /交接中/);
  assert.equal(botCommandAvailability(bot).enabled, true);
  assert.match(botCommandAvailability(bot).message, /排队/);
  assert.equal(botCommandAvailability({ ...bot, canReceive: false }).enabled, false);
  assert.throws(() => parseBotctlReadiness({ ready: false, can_receive: "true", reason: null }), /格式无效/);
  assert.deepEqual(botCommandAvailability({ ready: true, reason: null }), {
    enabled: true,
    message: "机器人已就绪，可以发送快捷指令。",
    warning: false,
  });
});

test("状态过期不能推断主控停止，也不建议直接重启", () => {
  const stale = { ready: false, reason: "state_stale" };
  assert.equal(controllerStatus(stale), "机器人状态过期");
  assert.equal(controllerStatus(null), "机器人状态未知");
  assert.equal(controllerStatus({ ready: true, reason: null }), "机器人已就绪");
  const result = botCommandAvailability(stale);
  assert.ok(!result.enabled && result.warning);
  assert.match(result.message, /状态已过期.*无法判断主控.*仍可请求停止/);
  assert.doesNotMatch(result.message, /已停止|未运行|script start/);
});

test("只把原生明确过期的采样与首次启动、普通查询故障区分开", () => {
  const stale = { ready: false, reason: "stale_bridge_state" };
  const unknown = { ready: false, reason: "workbench_status_failed" };
  const client = (reason: string, running = true) => ({ ok: true, data: { running, stage: "STARTING", unavailable: [reason] } });
  assert.equal(nativeSampleStale(client("原生观察状态尚未恢复有效采样。"), unknown), true);
  assert.equal(nativeSampleStale(client("原生观察状态尚未发布。"), unknown), false);
  assert.equal(nativeSampleStale(client(""), unknown), false);
  assert.equal(nativeSampleStale(client("", false), stale), false);
  assert.equal(nativeSampleStale(client(""), stale), true);
  assert.equal(controllerStatus(stale), "机器人状态待确认");
  const availability = botCommandAvailability(stale);
  assert.ok(availability.warning && !availability.enabled);
  assert.match(availability.message, /原生采样已过期.*无法确认机器人状态.*自动刷新/);
  assert.doesNotMatch(availability.message, /已停止|未运行|正在启动|script start/);
});
