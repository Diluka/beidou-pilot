import { notFound } from "next/navigation";
import HuntAnalysis from "../../hunt-analysis";
import "../hunts.css";
import "../timeline.css";
import "../supplies.css";

export const metadata = { title: "狩猎分析 · 北斗工作台" };
export const instant = false;

export default async function Page({ params, searchParams }: {
  params: Promise<{ environment: string }>;
  searchParams: Promise<{ role?: string | string[] }>;
}) {
  const { environment } = await params;
  if (environment !== "dev" && environment !== "live") notFound();
  const { role } = await searchParams;
  const initialRole = typeof role === "string" && role.startsWith(`${environment}/`) ? role : "";
  return <HuntAnalysis key={`${environment}:${initialRole}`} environment={environment} initialRole={initialRole} />;
}
