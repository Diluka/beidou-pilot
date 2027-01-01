import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test, { type TestContext } from "node:test";

function fixture(t: TestContext) {
  const root = mkdtempSync(path.join(tmpdir(), "beidou-history-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  function run(body: string) {
    const result = spawnSync(process.execPath, ["--input-type=module", "--eval", `
      import assert from 'node:assert/strict';
      import { setTimeout as wait } from 'node:timers/promises';
      import { startJob, getJob, activeJob, publicJob, listJobs, JobBusy } from './lib/jobs.ts';
      const role = 'dev/check';
      const step = { program: process.execPath, arguments: ['-e',
        'require("node:fs").appendFileSync(process.env.EVENTS, "x"); console.log(process.argv[1])',
        JSON.stringify({ok:false,error:{message:'private-key',code:'private-code',details:{password:'private-value'}}})],
        display: 'private-command', timeoutMs: 3000 };
      ${body}
    `], {
      cwd: new URL("..", import.meta.url), timeout: 10000, encoding: "utf8",
      env: { ...process.env, BEIDOU_WEB_SESSION_FILE: path.join(root, "session.json"), EVENTS: path.join(root, "events") },
    });
    assert.equal(result.status, 0, result.stderr);
    return result.stdout.trim();
  }
  return { root, run };
}

test("跨进程只恢复安全摘要，未完成项为未知，不占用角色或重放", t => {
  const { root, run } = fixture(t);
  const id = run(`
    const { job } = await startJob(role, 'move', 'private-label', [step], { source: 'agent', runId: 'private/path' });
    const route = await import('./lib/jobs.ts?second-route');
    assert.equal(route.activeJob(role).id, job.id);
    await assert.rejects(startJob(role, 'open', '启动', [step]), JobBusy);
    while (!getJob(job.id).finishedAt) await wait(10);
    assert.match(getJob(job.id).output, /private-key/);
    console.log(job.id);
    // 模拟控制台在提交之后、执行前退出，不把子进程留在后台。
    void startJob(role, 'combat', '战斗', [step], { source: 'director', runId: 'r1' });
    process.exit(0);
  `);
  run(`
    const [pending, failure] = listJobs(role);
    assert.equal(failure.id, '${id}');
    assert.equal(failure.status, 'failed');
    assert.equal(failure.source, 'agent');
    assert.equal(failure.output, '');
    assert.equal(pending.status, 'unknown');
    assert.equal(pending.source, 'director');
    assert.equal(pending.runId, 'r1');
    assert.equal(activeJob(role), null);
    assert.deepEqual(listJobs('live/check'), []);
    assert.doesNotMatch(JSON.stringify(publicJob(failure)), /private|output/);
  `);
  assert.equal(readFileSync(path.join(root, "events"), "utf8"), "x");
  assert.doesNotMatch(readFileSync(path.join(root, "jobs.sqlite"), "utf8"), /private|output/);
});

test("重启后可查看抽奖阻断原因和进度，不复制原始输出、奖品或错误正文", t => {
  const { root, run } = fixture(t);
  run(`
    import { openHistory } from './lib/job-history.ts';
    openHistory().save([{ id: 'blocked', role, action: 'gacha', source: 'web', status: 'failed',
      gachaStop: { pool: 4, requested: 3, drawn: 1, lastConfirmedTickets: 50,
        workflow: { step: '激活背包', attempts: 2, reason: 'private-reason' } },
      errorCode: 'window_blocked', resultMessage: 'private-text', output: 'private-output',
      createdAt: '2027-01-01T04:30:11Z', finishedAt: '2027-01-01T04:30:12Z' }]);
  `);
  run(`
    const job = publicJob(listJobs(role)[0]);
    assert.equal(job.errorCode, 'window_blocked');
    assert.equal(job.finishedAt, '2027-01-01T04:30:12Z');
    assert.match(job.resultMessage, /废弃都市.*已确认 1.3.*50 张.*激活背包.*尝试 2 次.*窗口.*关闭/);
    assert.doesNotMatch(JSON.stringify(job), /private/);
  `);
  assert.doesNotMatch(readFileSync(path.join(root, "jobs.sqlite"), "utf8"), /private/);
});

test("持久作业有界且按最近提交在前排列", t => {
  const { run } = fixture(t);
  run(`
    for (let i = 0; i < 105; i++) {
      await startJob(role, 'open', '启动', [], { runId: 'run-' + i });
      await Promise.resolve();
    }
  `);
  run(`
    const jobs = listJobs(role);
    assert.equal(jobs.length, 100);
    assert.equal(jobs[0].runId, 'run-104');
    assert.equal(jobs.at(-1).runId, 'run-5');
  `);
});

test("入账失败不执行，终态写入失败不报成功也不重试", t => {
  const { root, run } = fixture(t);
  run(`
    import { DatabaseSync } from 'node:sqlite';
    listJobs(role);
    const db = new DatabaseSync(${JSON.stringify(path.join(root, "jobs.sqlite"))});
    const fail = "CREATE TRIGGER fail BEFORE INSERT ON history BEGIN SELECT RAISE(ABORT, 'disk failure'); END";
    db.exec(fail);
    await assert.rejects(startJob(role, 'cli', '命令', [step]), /disk failure/);
    assert.equal(activeJob(role), null);
    assert.equal(listJobs(role).length, 0);
    db.exec('DROP TRIGGER fail');
    const { job } = await startJob(role, 'cli', '命令', [step]);
    db.exec(fail);
    while (!getJob(job.id).finishedAt) await wait(10);
    assert.equal(getJob(job.id).status, 'unknown');
    assert.equal(publicJob(getJob(job.id)).errorCode, 'history_write_failed');
    db.close();
  `);
  run(`assert.equal(listJobs(role)[0].status, 'unknown');`);
  assert.equal(readFileSync(path.join(root, "events"), "utf8"), "x");
});
