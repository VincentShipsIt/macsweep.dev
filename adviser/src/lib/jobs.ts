import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import type { Device, Job, PrismaClient } from "../generated/prisma/client";
import {
  cleanupParams,
  jobResult,
  MAX_REPORT_BYTES,
  scanParams,
  scanReport,
  type JobResult,
  type ScanReport,
} from "./contract";

export const JOB_LIFETIME_MS = 24 * 60 * 60 * 1000;
export const SCAN_LEASE_MS = 30 * 60 * 1000;
/** Long enough for a person to come back and review. */
export const CLEANUP_LEASE_MS = 2 * 60 * 60 * 1000;
export const MAX_SCAN_ATTEMPTS = 2;
export const MAX_DEVICES = 10;
export const MAX_OPEN_JOBS = 3;
export const MAX_JOBS_PER_DAY = 50;

export type JobErrorCode =
  | "not_found"
  | "not_paired"
  | "device_limit"
  | "too_many_jobs"
  | "invalid"
  | "stale_scan"
  | "not_leased"
  | "too_large";

export class JobError extends Error {
  constructor(readonly code: JobErrorCode, message: string) {
    super(message);
  }
}

const hash = (secret: string) => createHash("sha256").update(secret).digest("hex");

/**
 * Pairing, jobs and receipts. Every call is scoped to a user or to a device
 * that proved its secret, and someone else's record looks like a missing one.
 */
export class JobService {
  constructor(
    private readonly db: PrismaClient,
    private readonly now: () => Date = () => new Date(),
  ) {}

  // MARK: Devices

  async pair(userId: string, name: string): Promise<{ device: Device; secret: string }> {
    const secret = randomBytes(32).toString("base64url");
    const device = await this.db.$transaction(async (tx) => {
      await tx.$queryRaw`SELECT 1 FROM "user" WHERE id = ${userId} FOR UPDATE`;
      const active = await tx.device.count({ where: { userId, revokedAt: null } });
      if (active >= MAX_DEVICES) {
        throw new JobError("device_limit", `You can pair up to ${MAX_DEVICES} Macs. Revoke one first.`);
      }
      return tx.device.create({ data: { userId, name: name.slice(0, 60), secretHash: hash(secret) } });
    });
    return { device, secret };
  }

  devices(userId: string): Promise<Device[]> {
    return this.db.device.findMany({ where: { userId, revokedAt: null }, orderBy: { createdAt: "asc" } });
  }

  /** Stops the Mac at once: its next call fails and its waiting jobs are cancelled. */
  async revoke(userId: string, deviceId: string): Promise<void> {
    const now = this.now();
    await this.db.$transaction(async (tx) => {
      const { count } = await tx.device.updateMany({
        where: { id: deviceId, userId, revokedAt: null },
        data: { revokedAt: now },
      });
      if (count === 0) throw new JobError("not_found", "That Mac is not paired.");
      await tx.job.updateMany({
        where: { deviceId, state: "queued" },
        data: { state: "cancelled", finishedAt: now },
      });
    });
  }

  /** Both the signed-in user and the device secret must match. */
  async authenticate(userId: string, deviceId: string, secret: string): Promise<Device> {
    const device = await this.db.device.findFirst({ where: { id: deviceId, userId, revokedAt: null } });
    const expected = Buffer.from(device?.secretHash ?? hash(""), "hex");
    const matches = timingSafeEqual(expected, Buffer.from(hash(secret), "hex"));
    if (!device || !matches) throw new JobError("not_paired", "That Mac is not paired.");
    return this.db.device.update({ where: { id: device.id }, data: { lastSeenAt: this.now() } });
  }

  // MARK: Assistant side

  requestScan(userId: string, deviceId: string, input: unknown): Promise<Job> {
    const params = scanParams.safeParse(input);
    if (!params.success) throw new JobError("invalid", "Unknown scan options.");
    return this.enqueue(userId, deviceId, "scan", params.data);
  }

  /** A cleanup can only name findings from one fresh scan of the same Mac. */
  async requestCleanup(userId: string, deviceId: string, input: unknown): Promise<Job> {
    const params = cleanupParams.safeParse(input);
    if (!params.success) throw new JobError("invalid", "Name a scan and at least one of its findings.");
    const scan = await this.job(userId, params.data.scanId);
    if (scan.deviceId !== deviceId || scan.kind !== "scan") {
      throw new JobError("not_found", "That scan does not belong to this Mac.");
    }
    if (scan.state !== "finished") {
      throw new JobError("stale_scan", "That scan is not finished or has expired. Scan again.");
    }
    const known = new Set(scanReport.parse(scan.result).findings.map((finding) => finding.id));
    const findingIds = [...new Set(params.data.findingIds)];
    if (findingIds.some((id) => !known.has(id))) {
      throw new JobError("invalid", "Some findings are not in that scan.");
    }
    return this.enqueue(userId, deviceId, "cleanup", { scanId: scan.id, findingIds });
  }

  async job(userId: string, jobId: string): Promise<Job> {
    await this.settle();
    const job = await this.db.job.findFirst({ where: { id: jobId, device: { userId } } });
    if (!job) throw new JobError("not_found", "No such job.");
    return job;
  }

  async latestScan(userId: string, deviceId: string): Promise<{ job: Job; report: ScanReport } | null> {
    await this.settle();
    const job = await this.db.job.findFirst({
      where: { deviceId, kind: "scan", state: "finished", device: { userId } },
      orderBy: { finishedAt: "desc" },
    });
    return job ? { job, report: scanReport.parse(job.result) } : null;
  }

  // MARK: Mac side

  /** Hands out the oldest waiting job. Two callers never get the same one. */
  async lease(device: Device): Promise<Job | null> {
    await this.settle();
    const now = this.now();
    return this.db.$transaction(async (tx) => {
      const rows = await tx.$queryRaw<{ id: string }[]>`
        SELECT id FROM "Job"
        WHERE "deviceId" = ${device.id} AND state = 'queued'
        ORDER BY "createdAt" LIMIT 1 FOR UPDATE SKIP LOCKED`;
      const id = rows[0]?.id;
      if (!id) return null;
      const job = await tx.job.findUniqueOrThrow({ where: { id } });
      const lease = job.kind === "scan" ? SCAN_LEASE_MS : CLEANUP_LEASE_MS;
      return tx.job.update({
        where: { id },
        data: { state: "leased", attempts: { increment: 1 }, leaseUntil: new Date(now.getTime() + lease) },
      });
    });
  }

  /**
   * Records what happened. Repeating it is harmless: the first result stays. A
   * cleanup marked interrupted still accepts its receipt, because losing the
   * connection must not hide what was removed.
   */
  async finish(device: Device, jobId: string, body: string): Promise<Job> {
    if (Buffer.byteLength(body) > MAX_REPORT_BYTES) throw new JobError("too_large", "The report is too large.");
    const result = parseResult(body);
    const { count } = await this.db.job.updateMany({
      where: {
        id: jobId,
        deviceId: device.id,
        kind: result.kind,
        OR: [{ state: "leased" }, { state: "interrupted", kind: "cleanup" }],
      },
      data: { state: "finished", result, finishedAt: this.now(), leaseUntil: null },
    });
    const job = await this.db.job.findFirst({ where: { id: jobId, deviceId: device.id } });
    if (!job) throw new JobError("not_found", "No such job.");
    // A stored result counts as received, even once it has expired.
    if (count === 0 && !(job.result !== null && job.kind === result.kind)) {
      throw new JobError("not_leased", "This job is no longer open.");
    }
    return job;
  }

  /** Deletes results a day after the request. */
  async purge(): Promise<number> {
    await this.settle();
    const { count } = await this.db.job.deleteMany({
      where: { expiresAt: { lte: this.now() }, state: { not: "leased" } },
    });
    return count;
  }

  // MARK: Internals

  private enqueue(userId: string, deviceId: string, kind: "scan" | "cleanup", params: object): Promise<Job> {
    const now = this.now();
    return this.db.$transaction(async (tx) => {
      // Locks the Mac's row, so parallel requests can't pass the limits together
      // and a revoke can't slip in between.
      const owned = await tx.$queryRaw<{ id: string }[]>`
        SELECT id FROM "Device"
        WHERE id = ${deviceId} AND "userId" = ${userId} AND "revokedAt" IS NULL FOR UPDATE`;
      if (owned.length === 0) throw new JobError("not_found", "That Mac is not paired.");
      const open = await tx.job.count({
        where: { deviceId, state: { in: ["queued", "leased"] }, expiresAt: { gt: now } },
      });
      const today = await tx.job.count({
        where: { deviceId, createdAt: { gt: new Date(now.getTime() - JOB_LIFETIME_MS) } },
      });
      if (open >= MAX_OPEN_JOBS || today >= MAX_JOBS_PER_DAY) {
        throw new JobError("too_many_jobs", "This Mac has too many requests. Wait for one to finish.");
      }
      return tx.job.create({
        data: { deviceId, kind, params, createdAt: now, expiresAt: new Date(now.getTime() + JOB_LIFETIME_MS) },
      });
    });
  }

  /**
   * Closes what time has overtaken. A scan whose Mac went quiet is offered once
   * more. A cleanup never is: it may have removed something already.
   */
  private async settle(): Promise<void> {
    const now = this.now();
    const lapsed = { state: "leased" as const, leaseUntil: { lte: now } };
    await this.db.$transaction([
      this.db.job.updateMany({
        where: { ...lapsed, kind: "cleanup" },
        data: { state: "interrupted", finishedAt: now },
      }),
      this.db.job.updateMany({
        where: { ...lapsed, kind: "scan", attempts: { gte: MAX_SCAN_ATTEMPTS } },
        data: { state: "interrupted", finishedAt: now },
      }),
      this.db.job.updateMany({
        where: { ...lapsed, kind: "scan" },
        data: { state: "queued", leaseUntil: null },
      }),
      this.db.job.updateMany({
        where: { state: { in: ["queued", "finished"] }, expiresAt: { lte: now } },
        data: { state: "expired" },
      }),
    ]);
  }
}

function parseResult(body: string): JobResult {
  let json: unknown;
  try {
    json = JSON.parse(body);
  } catch {
    throw new JobError("invalid", "The report is not valid JSON.");
  }
  const result = jobResult.safeParse(json);
  // Say nothing about the content: it could echo a path back into a log.
  if (!result.success) throw new JobError("invalid", "The report does not match the expected format.");
  return result.data;
}
