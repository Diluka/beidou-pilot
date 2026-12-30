import { z } from "zod";
import type { WorkbenchRunStatus } from "../contracts.ts";

export const catalogQuerySchema = z.strictObject({
  environment: z.enum(["dev", "live"]),
  name: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9_.-]*$/).optional().describe("精确工作台名，不含分区；指定后返回完整的已观察技能和装备"),
  job: z.int32().nonnegative().optional().describe("职业编号"),
  minLevel: z.int32().positive().optional(),
  maxLevel: z.int32().positive().optional(),
  skillId: z.int32().positive().optional().describe("已学技能编号"),
  equipmentId: z.int32().positive().optional().describe("已穿戴装备编号"),
  offset: z.int32().nonnegative().optional(),
  limit: z.int().min(1).max(100).optional(),
}).refine(q => q.minLevel === undefined || q.maxLevel === undefined || q.minLevel <= q.maxLevel,
  { message: "最低等级不能高于最高等级。" });

export type CatalogQuery = z.infer<typeof catalogQuerySchema>;

export interface CatalogRow {
  id: string;
  name: string;
  status: WorkbenchRunStatus | "unknown";
  freshness: "current" | "historical" | "unknown";
  source: "client" | null;
  characterId: number | null;
  characterName: string | null;
  job: number | null;
  level: number | null;
  mapId: number | null;
  channel: number | null;
  channelAt: number | null;
  observedAt: number | null;
  skillsAt: number | null;
  equipmentAt: number | null;
  skillsComplete: boolean;
  equipmentComplete: boolean;
  skills: { id: number; name: string | null; level: number }[];
  equipment: { id: number; name: string | null; slot: number }[];
}

export interface CatalogResult {
  items: (CatalogRow & {
    skillsFreshness: CatalogRow["freshness"];
    equipmentFreshness: CatalogRow["freshness"];
  })[];
  projection: "summary" | "detail";
  total: number;
  unknownCount: number;
  collectedAt: number;
}
