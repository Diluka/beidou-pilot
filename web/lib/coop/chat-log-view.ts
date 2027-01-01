import type { TraceStep } from "./chat-trace.ts";

export type Scene = {
  channel: "whisper" | "party";
  actors: {
    name: string; level: number; job: number; voice: string;
    jobName?: string; jobFamily?: string; jobStage?: number;
    partyRole?: string;
  }[];
  history: { sender: string; role: "player" | "actor"; canSpeak: boolean; text: string; source: string; focus?: boolean }[];
};

export type ChatSummary = {
  id: string;
  sessionId: string;
  startedAt: number;
  elapsedMs?: number;
  channel: Scene["channel"];
  sender: string;
  actors: string[];
  historyCount: number;
  status: "generating" | "silent" | "invalid" | "error" | "timeout" | "cancelled" | "dispatching" | "submitted" | "sent" | "failed" | "unconfirmed";
  callCount: number;
  queryCount: number;
  sentCount: number;
  inputTokens?: number;
  outputTokens?: number;
};

export type ChatCall = {
  id: string; name: string; arguments: string;
  state: "pending" | "rejected" | "cancelled" | "failed" | "submitted" | "sent" | "unconfirmed";
  replyTo?: string; submittedAt?: number; sentAt?: number;
  trace?: TraceStep[]; traceIncomplete?: boolean;
};

export type ChatQuery = {
  id: string; name: string; actor: string; arguments: string;
  scope?: "observable" | "private" | "reference";
  state: "pending" | "ok" | "unavailable" | "rejected" | "cancelled";
  elapsedMs?: number; result?: string;
};

export type ChatDetail = ChatSummary & {
  instructions: string;
  scene: Scene;
  firstStep?: { elapsedMs: number; inputTokens?: number; outputTokens?: number; text: string };
  answerMs?: number;
  queries: ChatQuery[];
  finalText?: string;
  calls: ChatCall[];
  reason?: string;
};

export type ChatLine = {
  seq: number; time: number; sender: string; text: string; source: string; outgoing: boolean;
};

export type ChatSession = {
  id: string;
  messages: (ChatLine & { roundId?: string })[];
};

export type ChatLogView = {
  mode: "disabled" | "waiting" | "ready";
  model?: string;
  rows: ChatSummary[];
  session?: ChatSession;
  detail?: ChatDetail;
};

// Rows arrive newest first. Filter whole sessions, never remove surrounding turns.
export function chatSessions(rows: ChatSummary[]) {
  const groups = new Map<string, ChatSummary[]>();
  for (const row of rows) {
    const group = groups.get(row.sessionId);
    if (group) group.push(row);
    else groups.set(row.sessionId, [row]);
  }
  return Array.from(groups, ([id, rounds]) => {
    const latest = rounds[0];
    const names = new Set(rounds.reverse().flatMap(row => [row.sender, ...row.actors]));
    return {
      id, latest, rounds, title: [...names].join(latest.channel === "party" ? "、" : " ↔ "),
      calls: rounds.reduce((n, r) => n + r.callCount, 0), sent: rounds.reduce((n, r) => n + r.sentCount, 0),
      queries: rounds.reduce((n, r) => n + r.queryCount, 0),
    };
  });
}
