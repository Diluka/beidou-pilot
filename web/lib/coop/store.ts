import { createClient } from "redis";
import type { WorkbenchEnvironment } from "../contracts.ts";

export type StoreHealth = "offline" | "ready" | "full";
export class StoreError extends Error {
  readonly reason: "offline" | "full" | "rejected";

  constructor(reason: StoreError["reason"]) {
    super(`Redis ${reason}`);
    this.reason = reason;
  }
}

interface Client {
  readonly isOpen: boolean;
  on(event: "error", listener: () => void): void;
  connect(): Promise<unknown>;
  destroy(): void;
  info(section: string): Promise<string>;
  get(key: string): Promise<string | null>;
  set(key: string, value: string, options: { PX: number }): Promise<unknown>;
  eval(script: string, options: { keys: string[]; arguments: string[] }): Promise<unknown>;
}

const deadlineMs = 750;
function newClient(): Client {
  return createClient({
    socket: {
      tls: false,
      path: process.env.BEIDOU_REDIS_SOCKET || "/run/beidou-redis/redis.sock",
      reconnectStrategy: false,
      connectTimeout: deadlineMs,
    },
    disableOfflineQueue: true,
    commandsQueueMaxLength: 256,
  });
}

function key(environment: WorkbenchEnvironment, suffix: string) {
  return `bd:v1:${environment}:${suffix}`;
}

/** Web backend only. Never buffer or resubmit an operation after losing its reply. */
export class CoopStore {
  private readonly makeClient: () => Client;
  private readonly timeoutMs: number;
  private connection?: { client: Client; connected: Promise<unknown> };
  private status: StoreHealth = "offline";

  constructor(makeClient = newClient, timeoutMs = deadlineMs) {
    this.makeClient = makeClient;
    this.timeoutMs = timeoutMs;
  }

  health(): StoreHealth {
    return this.status;
  }

  close(): void {
    const client = this.connection?.client;
    this.connection = undefined;
    this.status = "offline";
    if (client?.isOpen) client.destroy();
  }

  private async run<T>(command: (client: Client) => Promise<T>): Promise<T> {
    if (!this.connection) {
      const client = this.makeClient();
      client.on("error", () => {
        if (this.connection?.client === client) this.close();
      });
      this.connection = { client, connected: client.connect() };
    }
    const connection = this.connection;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      // Bound the entire handshake + reply, even if the socket opens but the server stalls.
      const value = await Promise.race([
        connection.connected.then(() => {
          if (connection !== this.connection) throw new StoreError("offline");
          return command(connection.client);
        }),
        new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new StoreError("offline")), this.timeoutMs);
        }),
      ]);
      if (connection !== this.connection) throw new StoreError("offline");
      if (this.status === "offline") this.status = "ready";
      return value;
    } catch (error) {
      if (connection === this.connection) {
        if (error instanceof Error && /\bOOM\b/.test(error.message)) {
          this.status = "full";
          throw new StoreError("full");
        }
        if (error instanceof Error && /^(ERR |WRONGTYPE |The queue is full)/.test(error.message)) {
          throw new StoreError("rejected");
        }
        this.close();
      }
      throw new StoreError("offline");
    } finally {
      clearTimeout(timer);
    }
  }

  async probe(): Promise<StoreHealth> {
    try {
      // A PING (or a successful read) alone doesn't tell us whether writes can resume.
      const info = await this.run((client) => client.info("memory"));
      const used = Number(/^used_memory:(\d+)/m.exec(info)?.[1]);
      const limit = Number(/^maxmemory:(\d+)/m.exec(info)?.[1]);
      this.status = used >= limit && limit > 0 ? "full" : "ready";
    } catch (error) {
      if (!(error instanceof StoreError)) throw error;
      this.status = error.reason === "full" ? "full" : "offline";
    }
    return this.status;
  }

  get(environment: WorkbenchEnvironment, suffix: string): Promise<string | null> {
    return this.run((client) => client.get(key(environment, suffix)));
  }

  async set(environment: WorkbenchEnvironment, suffix: string, value: string, ttlMs: number): Promise<void> {
    await this.run((client) => client.set(key(environment, suffix), value, { PX: ttlMs }));
  }

  // Only trusted backend scripts; pass every key as a suffix, never via ARGV or script interpolation.
  eval(environment: WorkbenchEnvironment, script: string, keys: string[], args: string[]): Promise<unknown> {
    return this.run((client) => client.eval(script, {
      keys: keys.map((suffix) => key(environment, suffix)), arguments: args,
    }));
  }
}
