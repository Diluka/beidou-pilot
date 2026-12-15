import { randomUUID } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import type { SessionSource } from "../protocol.ts";
import { Checkpoint } from "./checkpoint.ts";
import { barrierOpen, checkContext, sameSource, solution, withdraw } from "./model.ts";
import type { Fact, Mission, Ready } from "./model.ts";

function checkObservation(m: Mission, event: Fact | Ready, now: number): void {
  const member = checkContext(m, event.source, event.context, now);
  if (member.mapId !== event.payload.mapId || member.sceneGeneration !== event.payload.sceneGeneration) {
    throw new Error("identity_mismatch");
  }
  if (event.observedAt < m.verifiedAt || event.observedAt > now || now >= event.expiresAt) throw new Error("expired");
}

function held(m: Mission, owner: number, token: number, now: number) {
  const p = m.permit;
  if (!p || p.owner !== owner || p.token !== token || now >= p.expiresAt) throw new Error("stale_permit");
  return p;
}

export class Barrier extends Checkpoint {
  protected running(m: Mission, now: number): void {
    if (m.status !== "running") throw new Error("not_running");
    if (m.deadline !== undefined && now >= m.deadline) throw new Error("expired");
  }

  fact(expected: Mission, event: Fact): Mission {
    return this.change(expected, (m, now) => {
      this.running(m, now);
      checkObservation(m, event, now);
      if (m.facts.some(f => sameSource(f.source, event.source) &&
          (f.sequence >= event.sequence || f.messageId === event.messageId))) throw new Error("stale_sequence");
      m.facts = m.facts.filter(f => f.expiresAt > now);
      m.facts.push({ ...event, shared: false });
    });
  }

  promote(expected: Mission, source: SessionSource, messageId: string): Mission {
    return this.change(expected, (m, now) => {
      this.running(m, now);
      const fact = m.facts.find(f => f.messageId === messageId && sameSource(f.source, source));
      if (!fact || fact.shared || fact.payload.basis !== "direct" || !m.subjects.includes(fact.payload.subject)) {
        throw new Error("not_shareable");
      }
      checkObservation(m, fact, now);
      fact.shared = true;
      delete m.permit;
    });
  }

  // Only a trusted stage rule may supply a witnessed human; this is not a wire field.
  ready(expected: Mission, event: Ready, participant = event.source.characterId): Mission {
    return this.change(expected, (m, now) => {
      this.running(m, now);
      checkObservation(m, event, now);
      if (event.payload.barrierId !== (m.barrierId ?? m.stageId) || !m.required.includes(participant) ||
          !m.required.includes(event.source.characterId)) {
        throw new Error("wrong_barrier");
      }
      if (participant !== event.source.characterId && !m.members.some(member => member.characterId === participant &&
          !member.source && member.scene?.sceneId === event.context.sceneId && now < member.scene.expiresAt)) {
        throw new Error("invalid_witness");
      }
      const old = m.readiness.find(r => r.participant === participant);
      if ((old && old.observedAt > event.observedAt) || m.readiness.some(r => sameSource(r.source, event.source) &&
          (r.sequence >= event.sequence || r.messageId === event.messageId))) {
        throw new Error("stale_sequence");
      }
      if (!event.payload.ready || !barrierOpen(m, now)) delete m.permit;
      m.readiness = m.readiness.filter(r => r !== old).concat({ ...event, participant });
    });
  }

  claim(expected: Mission, owner: number, answer: number[], expiresAt: number): Mission {
    return this.change(expected, (m, now) => {
      this.running(m, now);
      if (!barrierOpen(m, now)) throw new Error("not_ready");
      if (!m.required.includes(owner) || !m.members.some(member => member.characterId === owner && member.source)) {
        throw new Error("invalid_owner");
      }
      if (m.permit && m.permit.expiresAt > now) throw new Error("occupied");
      if (!isDeepStrictEqual(solution(m, now), answer)) throw new Error("wrong_answer");
      if (m.operations.some(op => op.stageId === m.stageId && (op.attempt === m.attempt ||
          op.result === "success" || isDeepStrictEqual(op.answer, answer)))) throw new Error("already_tried");
      // A later heartbeat cannot extend a grant past the evidence used to issue it.
      const deadline = Math.min(expiresAt, m.deadline ?? Infinity, ...m.readiness.map(r => r.expiresAt),
        ...m.members.filter(member => m.required.includes(member.characterId)).map(member => member.scene!.expiresAt),
        ...m.facts.filter(f => f.shared && f.expiresAt > now).map(f => f.expiresAt));
      if (!(now < deadline)) throw new Error("expired");
      m.permit = { owner, token: ++m.token, answer, expiresAt: deadline, operationId: randomUUID() };
    });
  }

  release(expected: Mission, owner: number, token: number): Mission {
    return this.change(expected, (m, now) => {
      held(m, owner, token, now);
      delete m.permit;
    });
  }

  submit(expected: Mission, owner: number, token: number): Mission {
    return this.change(expected, (m, now) => {
      const permit = held(m, owner, token, now);
      if (!barrierOpen(m, now) || !isDeepStrictEqual(solution(m, now), permit.answer)) throw new Error("not_ready");
      const target = m.members.find(member => member.characterId === owner)!.source!;
      // Persist the one-shot send intent as unknown BEFORE returning it to the simulator.
      m.operations.push({ ...permit, target, environment: m.environment, missionId: m.missionId, stageId: m.stageId,
        attempt: m.attempt, submittedAt: now, result: "unknown" });
      withdraw(m);
      m.status = "reconciling";
    });
  }

  resolve(expected: Mission, operationId: string, result: "success" | "failure",
          evidence: { observedAt: number; basis: string }): Mission {
    return this.change(expected, (m, now) => {
      const op = m.operations.find(o => o.operationId === operationId && o.attempt === m.attempt && o.stageId === m.stageId);
      if (!op || op.result !== "unknown" || m.status !== "reconciling") throw new Error("stale_operation");
      if (!evidence.basis.trim() || evidence.observedAt < op.submittedAt || evidence.observedAt > now) {
        throw new Error("missing_evidence");
      }
      op.result = result;
      op.evidence = evidence;
      // Recording an outcome does not verify that the participants are still present.
    });
  }
}
