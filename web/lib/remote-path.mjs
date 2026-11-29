const remotePath = /^\/api\/workbenches\/(live|dev)\/([A-Za-z0-9][A-Za-z0-9_.-]*)\/remote$/;

function forwardedProtocol(request) {
  const value = request.headers["x-forwarded-proto"];
  return (Array.isArray(value) ? value[0] : value?.split(",", 1)[0])?.trim() || "http";
}

export function parseRemotePath(url) {
  try {
    const pathname = new URL(url || "/", "http://localhost").pathname;
    const match = remotePath.exec(pathname);
    return match ? `${match[1]}/${match[2]}` : null;
  } catch {
    return null;
  }
}

export function expectedOrigin(request) {
  return `${forwardedProtocol(request)}://${request.headers.host}`;
}

export { forwardedProtocol };
