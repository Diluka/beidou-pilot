import { createServer } from "node:http";
import { attachGateway } from "../../lib/coop/gateway.ts";
import { MissionEngine } from "../../lib/coop/mission/index.ts";
import { observe, type State } from "./observe.ts";

const [flag, a, b, ...coordinates] = process.argv.slice(2);
const net = process.env.BEIDOU_COOP_DEV_NET ?? "";
if (flag !== "--isolated-dev" || !/^10\.\d{1,3}\.\d{1,3}$/.test(net) || /^10\.251\.24[01]$/.test(net) ||
    a === b || ![a, b].every(role => /^dev\/[\p{L}\p{N}][\p{L}\p{N}_.-]*$/u.test(role))) {
  throw new Error("请用 tools/coop-drill/run.sh 显式指定独立 dev 环境与两个角色");
}
const names = [a.slice(4), b.slice(4)];
const [ax, ay, bx, by] = coordinates.map(Number);
if (coordinates.length && (coordinates.length !== 4 || !coordinates.every(n => /^-?\d+$/.test(n) && Number.isSafeInteger(+n)) ||
    (Math.abs(ax - bx) <= 48 && Math.abs(ay - by) <= 48))) throw new Error("请指定两个互不重叠的 ±24px 站位");

const engine = new MissionEngine(":memory:", "dev");
const observer = observe(engine, names, coordinates.length ? [{ x: ax, y: ay }, { x: bx, y: by }] : []);
const server = createServer((_, response) => response.writeHead(404).end());
const gateway = attachGateway(server, {
  async onBot(event, message) {
    const { source } = message;
    if (source.environment !== "dev" || !("workbench" in source) || !names.includes(source.workbench)) {
      return { ok: false, code: "identity_mismatch" };
    }
    if (event === "session.hello") {
      console.log(JSON.stringify({ at: Date.now(), event, role: source.workbench === names[0] ? "A" : "B" }));
    } else if (event === "state.update") {
      const receipt = observer.update(message as State);
      if (receipt) console.log(JSON.stringify(receipt));
    } else if (event !== "presence.heartbeat") {
      return { ok: false, code: "unsupported_event" };
    }
    return { ok: true };
  },
  onDisconnect(source) {
    const receipt = observer.disconnect(source.workbench);
    if (receipt) console.log(JSON.stringify(receipt));
  },
}, { root: "/drill", authenticated: async () => false });
server.listen(3000, `${net}.2`, () => console.log(JSON.stringify({ at: Date.now(), event: "listening" })));
async function stop() {
  await gateway.close();
  engine.close();
}
process.once("SIGINT", stop);
process.once("SIGTERM", stop);
