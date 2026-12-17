"use client";

import { useEffect, useState } from "react";
import { io } from "socket.io-client";
import type { ViewIdentity, ViewUpdate } from "../lib/coop/views.ts";
import type { FleetView } from "../lib/fleet-view.ts";
import type { HuntAnalysis } from "../lib/hunt-analysis.ts";

type Result = FleetView | HuntAnalysis | string;
export const fleetExpired = "状态已过期，等待刷新";
type Connection = {
  connected: boolean;
  on(event: "connect", listener: () => void): void;
  on(event: "disconnect", listener: (reason: string) => void): void;
  on(event: "view.updated", listener: (update: ViewUpdate) => void): void;
  emit(event: "view.subscribe" | "view.unsubscribe", view: ViewIdentity): void;
  disconnect(): void;
};

type Snapshot = {
  ok: boolean; version: number; generatedAt: number; serverAt: number; analysis?: HuntAnalysis; fleet?: FleetView;
};

export function watchCoopView(identity: ViewIdentity, socket: Connection, display: (result: Result) => void): () => void {
  const { environment } = identity;
  const role = identity.view === "hunt" ? `${environment}/${identity.workbench}` : null;
  const url = identity.view === "hunt" ? `/api/workbenches/${environment}/${encodeURIComponent(identity.workbench)}/hunt-analysis`
    : `/api/fleet/${environment}`;
  const interval = role ? 3000 : 1000;
  let active = true, connectedBefore = false, subscribed = false;
  let current: ViewUpdate | undefined;
  let clockOffset = 0;
  let request: AbortController | undefined;
  let next: ReturnType<typeof setTimeout>, expiry: ReturnType<typeof setTimeout>;

  function stop() {
    active = false;
    request?.abort();
    clearTimeout(next);
    clearTimeout(expiry);
    if (socket.connected && subscribed) socket.emit("view.unsubscribe", identity);
    socket.disconnect();
  }

  function show(update: ViewUpdate) {
    current = update;
    clearTimeout(expiry);
    // Convert the server's absolute deadline using the earliest possible local
    // response time. A delayed push or cached snapshot cannot restart the lease.
    const remaining = update.data.validForMs - Math.max(0, Date.now() + clockOffset - update.generatedAt);
    const expire = () => display(update.view === "hunt" ? { ...update.data, validForMs: 0 } : fleetExpired);
    if (update.view === "fleet" && update.data.service !== "online") display(update.data);
    else if (remaining <= 0) expire();
    else {
      display({ ...update.data, validForMs: remaining });
      expiry = setTimeout(expire, remaining);
    }
  }

  function follow() {
    clearTimeout(next);
    if (socket.connected && !subscribed) {
      subscribed = true;
      socket.emit("view.subscribe", identity);
    }
    next = setTimeout(sync, socket.connected ? interval * 3 : interval);
  }

  async function sync() {
    if (!active || request) return;
    clearTimeout(next);
    const started = Date.now();
    const controller = request = new AbortController();
    const timeout = setTimeout(() => controller.abort(), role ? 5000 : 3000);
    try {
      const response = await fetch(url, { cache: "no-store", signal: controller.signal });
      if (!active || request !== controller) return;
      if (response.status === 401 || response.status === 403) {
        stop();
        display("会话已失效，请重新登录");
        return;
      }
      const { ok, version, generatedAt, serverAt, fleet, analysis } = await response.json() as Snapshot;
      if (!active || request !== controller) return;
      if (!response.ok || !ok || !Number.isSafeInteger(version) || !Number.isFinite(serverAt) || !Number.isFinite(generatedAt)) {
        throw new Error("视图版本无效");
      }
      clockOffset = serverAt - started;
      if (identity.view === "hunt" && analysis?.role === role) show({ ...identity, version, generatedAt, data: analysis });
      else if (identity.view === "fleet" && fleet?.environment === environment) show({ ...identity, version, generatedAt, data: fleet });
      else throw new Error("视图身份不匹配");
      follow();
    } catch {
      if (!active || request !== controller) return;
      clearTimeout(expiry);
      current = undefined;
      display(controller.signal.aborted ? "读取超时，将自动重试" : "读取失败，将自动重试");
      next = setTimeout(sync, interval);
    } finally {
      clearTimeout(timeout);
      if (request === controller) request = undefined;
    }
  }

  socket.on("connect", () => {
    if (!active) return;
    if (connectedBefore) {
      // An offline fallback may still be waiting on the previous server process.
      request?.abort();
      request = undefined;
      void sync();
    } else if (current && !request) follow();
    connectedBefore = true;
  });
  socket.on("disconnect", reason => {
    if (!active) return;
    subscribed = false;
    if (reason === "io server disconnect") {
      stop();
      display("订阅已撤销，请重新登录");
    } else void sync();
  });
  socket.on("view.updated", update => {
    if (!active || !subscribed || request || !current || update.view !== identity.view || update.environment !== environment) return;
    if (update.view === "hunt" && (`${environment}/${update.workbench}` !== role || update.data.role !== role)) return;
    if (update.view === "fleet" && update.data.environment !== environment) return;
    if (update.version <= current.version) return;
    if (update.version !== current.version + 1 || !Number.isFinite(update.generatedAt)) return void sync();
    if (update.view === "hunt" && update.order && current.view === "hunt") {
      const reports = new Map([...current.data.runs, ...update.data.runs].map(run => [run.id, run]));
      const runs = update.order.map(id => reports.get(id)).filter(run => run !== undefined);
      if (runs.length !== update.order.length) return void sync();
      show({ ...update, data: { ...update.data, runs } });
    } else show(update);
    follow();
  });
  void sync();
  return stop;
}

export function useCoopView(view: "hunt", id: string, open: boolean): HuntAnalysis | string;
export function useCoopView(view: "fleet", id: string, open: boolean): FleetView | string;
export function useCoopView(view: ViewIdentity["view"], id: string, open: boolean): Result {
  const [result, setResult] = useState<Result>("正在读取…");
  if (!open && result !== "正在读取…") setResult("正在读取…");
  useEffect(() => {
    if (!open) return;
    const [environment, workbench] = id.split("/");
    if (environment !== "dev" && environment !== "live") return;
    const identity: ViewIdentity = view === "hunt" ? { view, environment, workbench } : { view, environment };
    return watchCoopView(identity, io("/console", { transports: ["websocket"], forceNew: true }), setResult);
  }, [view, id, open]);
  return result;
}
