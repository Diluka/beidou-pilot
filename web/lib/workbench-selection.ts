export type WorkbenchEnvironment = "live" | "dev";

export function preferredWorkbench<T extends { id: string; environment: WorkbenchEnvironment }>(
  workbenches: T[],
  selectedId: string,
  environment: WorkbenchEnvironment,
): T | null {
  return workbenches.find((item) => item.id === selectedId && item.environment === environment) ??
    workbenches.find((item) => item.environment === environment) ?? null;
}
