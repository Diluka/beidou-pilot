import type { CoopMessage, MissionContext, SessionSource } from "../protocol.ts";
import type { Environment } from "../../fleet/protocol.ts";

// A view belongs to exactly one observer. Only the coordinator can assert a common scene.
export type Scene = {
  sceneId: string;
  world: string;
  channel: number;
  instanceEvidence: string;
  expiresAt: number;
};
export type Member = {
  characterId: number;
  source?: SessionSource;
  groupId: string;
  viewId: string;
  mapId: number;
  sceneGeneration: number;
  scene?: Scene;
};
export type MissionSpec = {
  missionId: string;
  partyId: number;
  partyRef: string;
  rosterVersion: number;
  members: Member[];
  stageId: string;
  required: number[];
  subjects: string[];
  barrierId?: string;
  deadline?: number;
  kind?: string;
  goal?: string;
  ruleVersion?: number;
};
export type Plan = CoopMessage<"assignment.update"> | CoopMessage<"assignment.cancel">;
export type Fact = CoopMessage<"fact.observed">;
export type Ready = CoopMessage<"barrier.ready">;
export type Permit = { owner: number; token: number; expiresAt: number; answer: number[]; operationId: string };
export type Operation = Permit & {
  environment: Environment;
  missionId: string;
  stageId: string;
  attempt: number;
  target: SessionSource;
  submittedAt: number;
  result: "unknown" | "success" | "failure";
  evidence?: { observedAt: number; basis: string };
};
export type Terminal = "completed" | "cancelled" | "failed";
export type Mission = MissionSpec & {
  environment: Environment;
  version: number;
  stages: string[];
  attempt: number;
  status: "forming" | "running" | "paused" | "reconciling" | Terminal;
  changedAt: number;
  verifiedAt: number;
  outbox: Plan[];
  assignments: Plan[];
  receipts: CoopMessage<"assignment.result">[];
  facts: (Fact & { shared: boolean })[];
  readiness: (Ready & { participant: number })[];
  token: number;
  permit?: Permit;
  operations: Operation[];
};

export function contextFor(m: Mission, member: Member): MissionContext {
  const { missionId, stageId, attempt, rosterVersion, partyRef } = m;
  return { missionId, stageId, attempt, rosterVersion, partyRef, groupId: member.groupId,
    sceneId: member.scene?.sceneId ?? member.viewId };
}

export function sameSource(a: SessionSource, b: SessionSource): boolean {
  return a.environment === b.environment && a.workbench === b.workbench && a.runId === b.runId &&
    a.instanceId === b.instanceId && a.characterId === b.characterId && a.sessionId === b.sessionId;
}

export function checkMembers(m: Mission, members: Member[], now: number): void {
  const bots = members.flatMap(member => member.source ? [member.source.workbench] : []);
  const ids = new Set(members.map(member => member.characterId));
  const views = new Set(members.map(member => member.viewId));
  if (!members.length || ids.size !== members.length || views.size !== members.length ||
      new Set(bots).size !== bots.length || m.required.some(id => !ids.has(id)) ||
      new Set(m.required).size !== m.required.length) throw new Error("invalid_roster");
  const scenes = new Map<string, string>();
  for (const { source, characterId, scene, mapId, viewId, groupId } of members) {
    if (!viewId || !groupId || (source && (source.environment !== m.environment || source.characterId !== characterId))) {
      throw new Error("identity_mismatch");
    }
    if (!scene) continue;
    const { sceneId, world, channel, instanceEvidence, expiresAt } = scene;
    const identity = JSON.stringify([world, channel, mapId, instanceEvidence]);
    if (!sceneId || views.has(sceneId) || !world || !instanceEvidence || !(expiresAt > now) ||
        (scenes.has(sceneId) && scenes.get(sceneId) !== identity)) throw new Error("invalid_scene");
    scenes.set(sceneId, identity);
  }
}

export function checkContext(m: Mission, source: SessionSource, ctx: MissionContext, now: number): Member {
  if (ctx.missionId !== m.missionId || ctx.stageId !== m.stageId || ctx.attempt !== m.attempt) {
    throw new Error("stale_attempt");
  }
  const member = m.members.find(item => item.characterId === source.characterId);
  if (!member?.source || !sameSource(member.source, source) || member.groupId !== ctx.groupId ||
      m.rosterVersion !== ctx.rosterVersion || (ctx.partyRef !== undefined && m.partyRef !== ctx.partyRef) ||
      (member.scene?.sceneId ?? member.viewId) !== ctx.sceneId) throw new Error("identity_mismatch");
  if (member.scene && now >= member.scene.expiresAt) throw new Error("expired_scene");
  return member;
}

export function withdraw(m: Mission): void {
  m.assignments = [];
  m.receipts = [];
  m.outbox = [];
  m.readiness = [];
  delete m.permit;
}

export function barrierOpen(m: Mission, now: number): boolean {
  const required = m.members.filter(member => m.required.includes(member.characterId));
  const sceneId = required[0]?.scene?.sceneId;
  return m.status === "running" && !!sceneId && (m.deadline === undefined || now < m.deadline) &&
    required.every(member => member.scene?.sceneId === sceneId && member.scene.expiresAt > now &&
      m.readiness.some(event => event.participant === member.characterId && event.payload.ready &&
        event.observedAt <= now && now < event.expiresAt));
}

export function solution(m: Mission, now: number): number[] {
  return m.subjects.map(subject => {
    const values = new Set(m.facts.filter(f => f.shared && f.payload.subject === subject &&
      f.observedAt <= now && now < f.expiresAt).map(f => f.payload.value));
    if (values.size !== 1) throw new Error(values.size ? "conflicting_facts" : "missing_fact");
    return [...values][0];
  });
}
