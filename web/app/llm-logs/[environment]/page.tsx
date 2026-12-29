import { notFound } from "next/navigation";
import ChatLogs from "../chat-logs";

export const metadata = { title: "LLM 日志 · 北斗工作台" };
export const instant = false;

export default async function Page({ params }: { params: Promise<{ environment: string }> }) {
  const { environment } = await params;
  if (environment !== "dev" && environment !== "live") notFound();
  return <ChatLogs key={environment} environment={environment} />;
}
