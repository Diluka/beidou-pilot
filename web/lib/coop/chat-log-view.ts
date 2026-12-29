export type Scene = {
  channel: "whisper" | "party";
  actors: { name: string; level: number; job: number; voice: string }[];
  history: { sender: string; text: string; source: string; focus?: boolean }[];
};

export type ChatSummary = {
  id: string;
  startedAt: number;
  elapsedMs?: number;
  channel: Scene["channel"];
  sender: string;
  actors: string[];
  historyCount: number;
  status: "generating" | "silent" | "invalid" | "error" | "timeout" | "cancelled" | "dispatching" | "submitted" | "sent" | "failed" | "unconfirmed";
  callCount: number;
  sentCount: number;
  inputTokens?: number;
  outputTokens?: number;
};

export type ChatCall = {
  id: string; name: string; arguments: string;
  state: "pending" | "rejected" | "cancelled" | "failed" | "submitted" | "sent" | "unconfirmed";
  replyTo?: string; submittedAt?: number; sentAt?: number;
};

export type ChatDetail = ChatSummary & {
  instructions: string;
  scene: Scene;
  finalText?: string;
  calls: ChatCall[];
  reason?: string;
};

export type ChatLogView = {
  mode: "disabled" | "waiting" | "ready";
  model?: string;
  rows: ChatSummary[];
  detail?: ChatDetail;
};
