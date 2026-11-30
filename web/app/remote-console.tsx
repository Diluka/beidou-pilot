"use client";

import type RFB from "@novnc/novnc";
import { useCallback, useEffect, useRef, useState } from "react";

interface RemoteConsoleProps {
  environment: "live" | "dev";
  name: string;
  running: boolean;
  busy: boolean;
  autoConnect?: boolean;
  detached?: boolean;
}

type ConnectionState = "idle" | "connecting" | "connected" | "disconnecting" | "error";

const maxInitialConnectAttempts = 30;

export default function RemoteConsole({ environment, name, running, busy, autoConnect = false, detached = false }: RemoteConsoleProps) {
  const screen = useRef<HTMLDivElement>(null);
  const client = useRef<RFB | null>(null);
  const pendingPopup = useRef<Window | null>(null);
  const autoConnectStarted = useRef(false);
  const autoConnectAttempts = useRef(0);
  const connectGeneration = useRef(0);
  const connectedOnce = useRef(false);
  const manualDisconnect = useRef(false);
  const retryTimer = useRef<number | null>(null);
  const [autoConnectTrigger, setAutoConnectTrigger] = useState(0);
  const [connection, setConnection] = useState<ConnectionState>("idle");
  const [error, setError] = useState("");

  function disconnect() {
    manualDisconnect.current = true;
    connectGeneration.current += 1;
    if (retryTimer.current !== null) {
      window.clearTimeout(retryTimer.current);
      retryTimer.current = null;
    }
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

  const completePopupHandoff = useCallback(() => {
    const popup = pendingPopup.current;
    pendingPopup.current = null;
    if (!popup || popup.closed) return;
    popup.location.replace(popupUrl);
    popup.focus();
  }, [popupUrl]);

  const scheduleInitialRetry = useCallback(() => {
    if (!autoConnect || manualDisconnect.current || connectedOnce.current || autoConnectAttempts.current >= maxInitialConnectAttempts) return false;
    setConnection("idle");
    setError("正在等待上一条远程连接释放，将自动重试。");
    retryTimer.current = window.setTimeout(() => {
      retryTimer.current = null;
      autoConnectStarted.current = false;
      setAutoConnectTrigger((value) => value + 1);
    }, 500);
    return true;
  }, [autoConnect]);

  const connect = useCallback(async () => {
    if (!screen.current || !running || client.current || (connection !== "idle" && connection !== "error")) return;
    const generation = ++connectGeneration.current;
    manualDisconnect.current = false;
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
        connectedOnce.current = true;
        setConnection("connected");
        setError("");
        remote.focus();
      });
      remote.addEventListener("disconnect", (event) => {
        if (client.current !== remote) return;
        const clean = (event as CustomEvent<{ clean: boolean }>).detail.clean;
        client.current = null;
        if (!scheduleInitialRetry()) {
          setConnection(clean ? "idle" : "error");
          if (!clean) setError("远程连接已中断。请确认客户端已用当前版本重建，且没有其他输入命令占用工作台。");
        }
        completePopupHandoff();
      });
      remote.addEventListener("securityfailure", () => {
        if (client.current === remote) setError("远程画面安全协商失败。");
      });
    } catch (connectError) {
      if (generation !== connectGeneration.current) return;
      client.current = null;
      if (!scheduleInitialRetry()) {
        setConnection("error");
        setError(connectError instanceof Error ? connectError.message : "远程控制连接失败。");
      }
    }
  }, [completePopupHandoff, connection, environment, name, running, scheduleInitialRetry]);

  function openDetached() {
    const popup = window.open("", `beidou-remote-${environment}-${name}`, "popup=yes,width=1280,height=800,resizable=yes,scrollbars=no");
    if (!popup) {
      setError("浏览器阻止了远程控制弹窗，请允许本站打开弹窗。");
      return;
    }
    if (!client.current && connection !== "connecting") {
      popup.location.replace(popupUrl);
      popup.focus();
      return;
    }

    popup.document.title = `${environment}/${name} · 正在迁移远程控制`;
    popup.document.body.textContent = "正在把远程控制迁移到独立窗口…";
    pendingPopup.current = popup;
    const hadClient = client.current !== null;
    disconnect();
    if (!hadClient) completePopupHandoff();
  }

  useEffect(() => {
    if (!autoConnect || !running || autoConnectStarted.current) return;
    autoConnectStarted.current = true;
    autoConnectAttempts.current += 1;
    void connect();
  }, [autoConnect, autoConnectTrigger, connect, running]);

  useEffect(() => {
    const blur = () => client.current?.blur();
    const release = () => {
      manualDisconnect.current = true;
      connectGeneration.current += 1;
      if (retryTimer.current !== null) {
        window.clearTimeout(retryTimer.current);
        retryTimer.current = null;
      }
      blur();
      client.current?.disconnect();
      client.current = null;
      completePopupHandoff();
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
  }, [completePopupHandoff, environment, name]);

  const status = connection === "connected" ? "已接管" : connection === "connecting" ? "连接中" : connection === "disconnecting" ? "断开中" : connection === "error" ? "连接异常" : "未连接";

  return (
    <div className="remote-console">
      <div className="remote-toolbar">
        <div>
          <strong>{status}</strong>
          <span>{connection === "connected" ? "点击画面后可直接使用键盘和鼠标。" : "同一工作台一次只允许一个浏览器接管。"}</span>
        </div>
        <div className="remote-actions">
          {!detached && <button className="ghost" disabled={!running || busy} onClick={openDetached}>弹出</button>}
          {connection === "connected" ? (
            <>
              <button className="ghost" onClick={() => client.current?.sendCtrlAltDel()}>Ctrl+Alt+Del</button>
              <button className="ghost" onClick={() => void screen.current?.parentElement?.requestFullscreen()}>全屏</button>
              <button className="danger" onClick={disconnect}>断开</button>
            </>
          ) : (
            <button className="primary" disabled={!running || busy || (connection !== "idle" && connection !== "error")} onClick={() => void connect()}>
              {connection === "connecting" ? "正在连接…" : connection === "disconnecting" ? "正在断开…" : "接管远程控制"}
            </button>
          )}
        </div>
      </div>
      <div className="remote-screen-shell">
        <div ref={screen} className="remote-screen" aria-label={`${environment}/${name} 远程桌面`} />
        {connection !== "connected" && (
          <div className="remote-placeholder">
            <strong>{busy ? "工作台任务进行中" : running ? "远程画面尚未连接" : "工作台未运行"}</strong>
            <span>{busy ? "等待当前任务完成后再接管输入。" : running ? "接管后将建立实时 RFB 画面，不再轮询 PNG。" : "先启动或重建工作台，再接管远程控制。"}</span>
          </div>
        )}
      </div>
      {error && <p className="remote-error">{error}</p>}
      <p className="hint">接管期间会独占客户端输入锁；清洁断开会先释放键鼠并让单次 VNC 会话自然退出。</p>
    </div>
  );
}
