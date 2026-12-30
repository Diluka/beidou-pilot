import { jobNames as names } from "../management.ts";
import type { ChatActor } from "./chat-mailbox.ts";

type ChatProfile = {
  jobName?: string; jobFamily?: string; jobStage?: number; partyRole?: string;
};

export function chatProfile(actor: ChatActor): ChatProfile {
  const { job, partyRole } = actor;
  const profile: ChatProfile = {};
  if (names[job]) {
    profile.jobName = names[job];
    if (job !== 0) profile.jobFamily = names[job - job % 100];
    profile.jobStage = job === 0 ? 0 : job % 100 === 0 ? 1 : 2 + job % 10;
  }
  if (partyRole) profile.partyRole = partyRole;
  return profile;
}
