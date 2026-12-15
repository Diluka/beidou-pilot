import { isDeepStrictEqual } from "node:util";
import type { CoopMessage } from "../protocol.ts";
import { Barrier } from "./barrier.ts";
import { checkContext, checkMembers, sameSource, withdraw } from "./model.ts";
import type { Member, Mission, Plan, Terminal } from "./model.ts";

export * from "./model.ts";
export { SimulatedExecutor } from "./simulated-executor.ts";

function available(m: Mission): void {
  if (m.operations.some(op => op.result === "unknown")) throw new Error("RECONCILE");
}

function membership(m: Mission, members: Member[], now: number): boolean {
  checkMembers(m, members, now);
  const old = new Map(m.members.map(member => [member.characterId, member]));
  return members.length === old.size && members.every(member => old.has(member.characterId));
}

export class MissionEngine extends Barrier {
  start(expected: Mission, verified: Member[]): Mission {
    return this.change(expected, (m, now) => {
      available(m);
      if (m.status !== "forming" && m.status !== "reconciling") throw new Error("invalid_transition");
      if (!membership(m, verified, now)) throw new Error("invalid_roster");
      if (m.deadline !== undefined && m.deadline <= now) throw new Error("expired");
      m.members = verified;
      m.verifiedAt = now;
      m.status = "running";
    });
  }

  pause(expected: Mission): Mission {
    return this.change(expected, m => {
      if (m.status !== "running") throw new Error("invalid_transition");
      withdraw(m);
      m.status = "paused";
    });
  }

  reconcile(expected: Mission): Mission {
    return this.change(expected, m => {
      if (m.status !== "paused") throw new Error("invalid_transition");
      m.status = "reconciling";
    });
  }

  finish(expected: Mission, status: Terminal): Mission {
    return this.change(expected, m => {
      available(m);
      if (status === "completed" && m.status !== "running") throw new Error("invalid_transition");
      withdraw(m);
      m.status = status;
    });
  }

  regroup(expected: Mission, members: Member[], rosterVersion = expected.rosterVersion, required = expected.required): Mission {
    return this.change(expected, (m, now) => {
      this.running(m, now);
      const changedConditions = !isDeepStrictEqual([...required].sort(), [...m.required].sort());
      m.required = required;
      const sameRoster = membership(m, members, now);
      if (rosterVersion < m.rosterVersion || (!sameRoster && rosterVersion === m.rosterVersion)) {
        throw new Error("stale_roster");
      }
      const old = new Map(m.members.map(member => [member.characterId, member]));
      const replaced = members.some(member => !isDeepStrictEqual(member.source, old.get(member.characterId)?.source));
      if (rosterVersion !== m.rosterVersion || replaced) {
        m.status = "paused";
        m.facts = [];
      } else if (!changedConditions && members.every(member => isDeepStrictEqual(member, old.get(member.characterId)))) {
        return; // A roster reorder or leadership change is not a tactical change.
      } else {
        m.facts = m.facts.filter(f => f.shared && now < f.expiresAt);
      }
      withdraw(m);
      m.members = members;
      m.rosterVersion = rosterVersion;
      m.verifiedAt = now;
    });
  }

  retry(expected: Mission): Mission {
    return this.change(expected, (m, now) => {
      available(m);
      this.running(m, now);
      withdraw(m);
      m.facts = [];
      m.attempt++;
      m.verifiedAt = now;
    });
  }

  advance(expected: Mission, stageId: string, subjects: string[], required: number[], barrierId = stageId): Mission {
    return this.change(expected, (m, now) => {
      this.running(m, now);
      if (!stageId || m.stages.includes(stageId)) throw new Error("reused_stage");
      withdraw(m);
      m.facts = [];
      m.stages.push(stageId);
      m.stageId = stageId;
      m.barrierId = barrierId;
      m.subjects = subjects;
      m.required = required;
      checkMembers(m, m.members, now);
      m.attempt = 1;
      m.verifiedAt = now;
    });
  }

  assign(expected: Mission, plans: Plan[]): Mission {
    return this.change(expected, (m, now) => {
      this.running(m, now);
      const targets = new Set<number>();
      const others = this.active().filter(other => other.missionId !== m.missionId);
      for (const plan of plans) {
        const { target, context, payload, expiresAt } = plan;
        const member = checkContext(m, target, context, now);
        const a = payload.assignment;
        if (plan.source.environment !== m.environment || a.bot_id !== `${m.environment}/${target.workbench}` ||
            targets.has(target.characterId) || a.character_id !== target.characterId || a.session_id !== target.sessionId ||
            a.map_id !== member.mapId || a.scene_generation !== member.sceneGeneration || a.party_id !== m.partyId) {
          throw new Error("identity_mismatch");
        }
        targets.add(target.characterId);
        if (now >= expiresAt || now >= a.lease_until_ms || plan.observedAt > now) throw new Error("expired");
        if (others.some(other => other.assignments.some(p => p.payload.assignment.phase !== "release" &&
          p.expiresAt > now && p.payload.assignment.lease_until_ms > now &&
          (p.target.characterId === target.characterId || p.target.workbench === target.workbench)))) {
          throw new Error("already_assigned");
        }
        const previous = m.assignments.find(p => p.target.characterId === target.characterId)?.payload.assignment;
        if (previous && (previous.epoch !== a.epoch || previous.generation > a.generation ||
            (previous.generation === a.generation && previous.revision >= a.revision))) throw new Error("stale_assignment");
      }
      m.assignments = m.assignments.filter(p => !targets.has(p.target.characterId)).concat(plans);
      m.receipts = m.receipts.filter(r => !targets.has(r.source.characterId));
      m.outbox = plans;
    });
  }

  result(expected: Mission, response: CoopMessage<"assignment.result">): Mission {
    return this.change(expected, (m, now) => {
      this.running(m, now);
      checkContext(m, response.source, response.context, now);
      const plan = m.assignments.find(p => sameSource(p.target, response.source));
      if (!plan || response.payload.assignmentId !== plan.payload.assignmentId ||
          !isDeepStrictEqual(plan.payload.assignment, response.payload.assignment) || now >= plan.expiresAt ||
          now >= plan.payload.assignment.lease_until_ms || now >= response.expiresAt || response.observedAt < plan.observedAt ||
          response.observedAt > now || m.receipts.some(r => sameSource(r.source, response.source) &&
            (r.messageId === response.messageId || r.sequence >= response.sequence))) throw new Error("stale_assignment");
      m.receipts = m.receipts.filter(r => !sameSource(r.source, response.source)).concat(response);
      m.outbox = m.outbox.filter(p => !sameSource(p.target, response.source));
    });
  }
}
