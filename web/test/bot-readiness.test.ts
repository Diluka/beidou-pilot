import assert from "node:assert/strict";
import test from "node:test";
import { botCommandAvailability, controllerStatus, parseBotctlReadiness } from "../lib/bot-readiness.ts";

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

test("只有已确认就绪的机器人开放快捷邮箱", () => {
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
