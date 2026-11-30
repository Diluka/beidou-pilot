"use client";

import { useEffect, useState } from "react";
import RemoteConsole from "./remote-console";

interface RemoteWindowProps {
  environment: "live" | "dev";
  name: string;
  handoff: boolean;
}

type SessionState = "checking" | "authenticated" | "unauthenticated" | "error";

export default function RemoteWindow({ environment, name, handoff }: RemoteWindowProps) {
  const [session, setSession] = useState<SessionState>("checking");
  const [ready, setReady] = useState(!handoff);

  useEffect(() => {
    document.title = `${environment}/${name} · 远程控制`;
    const controller = new AbortController();
    void fetch("/api/session", { cache: "no-store", signal: controller.signal })
      .then(async (response) => {
        const value: unknown = await response.json();
        if (typeof value !== "object" || value === null || !("authenticated" in value) || typeof value.authenticated !== "boolean") {
          throw new Error("控制台会话响应格式无效。");
        }
        setSession(value.authenticated ? "authenticated" : "unauthenticated");
      })
      .catch((error: unknown) => {
        if (error instanceof DOMException && error.name === "AbortError") return;
        setSession("error");
      });
    return () => controller.abort();
  }, [environment, name]);

  useEffect(() => {
    if (!handoff) return;
    const timer = window.setTimeout(() => setReady(true), 750);
    return () => window.clearTimeout(timer);
  }, [handoff]);

  if (session !== "authenticated") {
    return (
      <main className="remote-window remote-window-message">
        <p className="eyebrow">RFB / {environment.toUpperCase()}</p>
        <h1>{environment}/{name}</h1>
        <p>{session === "checking" ? "正在核验控制台会话…" : session === "unauthenticated" ? "请先在主控制台登录，然后刷新此窗口。" : "控制台会话核验失败，请刷新重试。"}</p>
        <div className="remote-actions">
          <button className="ghost" onClick={() => window.location.reload()}>刷新</button>
          <button className="danger" onClick={() => window.close()}>关闭窗口</button>
        </div>
      </main>
    );
  }

  return (
    <main className="remote-window">
      <header className="remote-window-heading">
        <div><p className="eyebrow">RFB / DISPLAY :97</p><h1>{environment}/{name}</h1></div>
        <button className="ghost" onClick={() => window.close()}>关闭窗口</button>
      </header>
      {ready ? (
        <RemoteConsole environment={environment} name={name} running busy={false} autoConnect detached />
      ) : (
        <div className="remote-window-message"><p>正在迁移远程控制…</p></div>
      )}
    </main>
  );
}
