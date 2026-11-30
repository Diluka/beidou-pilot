import { notFound } from "next/navigation";
import RemoteWindow from "@/app/remote-window";
import { parseRole } from "@/lib/contracts";

export const instant = false;

export default async function RemotePage({
  params,
}: {
  params: Promise<{ environment: string; name: string }>;
}) {
  const { environment, name } = await params;
  let role;
  try {
    role = parseRole(environment, name);
  } catch {
    notFound();
  }
  return <RemoteWindow environment={role.environment} name={role.name} />;
}
