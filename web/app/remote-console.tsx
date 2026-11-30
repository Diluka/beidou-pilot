"use client";

import type RFB from "@novnc/novnc";
import { useCallback, useEffect, useRef, useState } from "react";

interface RemoteConsoleProps {
  environment: "live" | "dev";
  name: string;
  running: boolean;
  autoConnect?: boolean;
  detached?: boolean;
}

type ConnectionState = "idle" | "connecting" | "connected" | "disconnecting" | "error";

export default function RemoteConsole({ environment, name, running, autoConnect = false, detached = false }: RemoteConsoleProps) {
  const screen = useRef<HTMLDivElement>(null);
  const client = useRef<RFB | null>(null);
  const autoConnectStarted = useRef(false);
  const connectGeneration = useRef(0);
  const [connection, setConnection] = useState<ConnectionState>("idle");
  const [error, setError] = useState("");

  function disconnect() {
    connectGeneration.current += 1;
    const remote = client.current;
    if (!remote) {
      setConnection("idle");
      return;
    }
    setConnection("disconnecting");
    remote.blur();
    remote.disconnect();
  }

  const popupUrl = `/remote/${environment}/${encodeURIComponent(name)}`;

  const connect = useCallback(async () => {
    if (!screen.current || !running || client.current || (connection !== "idle" && connection !== "error")) return;
    const generation = ++connectGeneration.current;
    setConnection("connecting");
    setError("");
    screen.current.replaceChildren();

    try {
      const { default: RFBClient } = await import("@novnc/novnc");
      if (generation !== connectGeneration.current || !screen.current) return;
      const protocol = window.location.protocol === "https:" ? "wss:" : "ws:";
      const remote = new RFBClient(
        screen.current,
        `${protocol}//${window.location.host}/api/workbenches/${environment}/${encodeURIComponent(name)}/remote`,
      );
      client.current = remote;
      remote.background = "#05090c";
      remote.compressionLevel = 2;
      remote.qualityLevel = 6;
      remote.focusOnClick = true;
      remote.resizeSession = false;
      remote.scaleViewport = true;
      remote.showDotCursor = true;
      remote.viewOnly = false;
      remote.addEventListener("connect", () => {
        if (client.current !== remote) return;
        setConnection("connected");
        setError("");
        remote.focus();
      });
      remote.addEventListener("disconnect", (event) => {
        if (client.current !== remote) return;
        const clean = (event as CustomEvent<{ clean: boolean }>).detail.clean;
        client.current = null;
        setConnection(clean ? "idle" : "error");
        if (!clean) setError("远程连接已中断。请确认工作台仍在运行后重试。");
      });
      remote.addEventListener("securityfailure", () => {
        if (client.current === remote) setError("远程画面安全协商失败。");
      });
    } catch (connectError) {
      if (generation !== connectGeneration.current) return;
      client.current = null;
      setConnection("error");
      setError(connectError instanceof Error ? connectError.message : "远程控制连接失败。");
    }
  }, [connection, environment, name, running]);

  function openDetached() {
    const popup = window.open(popupUrl, `beidou-remote-${environment}-${name}`, "popup=yes,width=1280,height=800,resizable=yes,scrollbars=no");
    if (!popup) {
      setError("浏览器阻止了远程控制弹窗，请允许本站打开弹窗。");
      return;
    }
    popup.focus();
  }

  useEffect(() => {
    if (!autoConnect || !running || autoConnectStarted.current) return;
    autoConnectStarted.current = true;
    void connect();
  }, [autoConnect, connect, running]);

  useEffect(() => {
    const blur = () => client.current?.blur();
    const release = () => {
      connectGeneration.current += 1;
      blur();
      client.current?.disconnect();
      client.current = null;
    };
    const restore = (event: PageTransitionEvent) => {
      if (event.persisted && !client.current) {
        setConnection("idle");
        setError("");
      }
    };
    window.addEventListener("blur", blur);
    window.addEventListener("pagehide", release);
    window.addEventListener("pageshow", restore);
    return () => {
      window.removeEventListener("blur", blur);
      window.removeEventListener("pagehide", release);
      window.removeEventListener("pageshow", restore);
      release();
    };
  }, [environment, name]);

  const status = connection === "connected" ? "已连接" : connection === "connecting" ? "连接中" : connection === "disconnecting" ? "断开中" : connection === "error" ? "连接异常" : "未连接";

  return (
    <div className="remote-console">
      <div className="remote-toolbar">
        <div className="remote-status">
          {detached && <h1>{environment}/{name}</h1>}
          <strong role="status">{status}</strong>
          {!detached && <span>{connection === "connected" ? "点击画面后可直接使用键盘和鼠标。" : "同一工作台可以同时从多个窗口连接。"}</span>}
        </div>
        <div className="remote-actions">
          {!detached && <button className="ghost" disabled={!running} onClick={openDetached}>弹出</button>}
          {connection === "connected" ? (
            <>
              <button className="ghost" onClick={() => client.current?.sendCtrlAltDel()}>Ctrl+Alt+Del</button>
              <button className="ghost" onClick={() => void screen.current?.parentElement?.requestFullscreen()}>全屏</button>
              <button className="danger" onClick={disconnect}>断开</button>
            </>
          ) : (
            <button className="primary" disabled={!running || (connection !== "idle" && connection !== "error")} onClick={() => void connect()}>
              {connection === "connecting" ? "正在连接…" : connection === "disconnecting" ? "正在断开…" : "连接远程控制"}
            </button>
          )}
        </div>
      </div>
      <div className="remote-screen-shell">
        <div ref={screen} className="remote-screen" aria-label={`${environment}/${name} 远程桌面`} />
        {connection !== "connected" && (
          <div className="remote-placeholder">
            <strong>{running ? "远程画面尚未连接" : "工作台未运行"}</strong>
            <span>{running ? "连接后将建立实时 RFB 画面，不再轮询 PNG。" : "先启动或重建工作台，再连接远程控制。"}</span>
          </div>
        )}
      </div>
      {error && <p className="remote-error">{error}</p>}
      {!detached && <p className="hint">每个窗口独立发送输入；多个窗口或 CLI/Lua 同时输入时，事件按实际到达顺序作用于客户端。</p>}
    </div>
  );
}
