import * as z from "zod";

/**
 * Everything a Mac may tell the service. There is deliberately no field for a
 * path, file name, command or error message: unknown keys are refused, and each
 * string is an ID or one of a fixed set of words.
 */
export const MAX_FINDINGS = 500;
export const MAX_REPORT_BYTES = 256 * 1024;

const bytes = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const count = z.number().int().min(0).max(10_000_000);
export const moduleId = z.string().regex(/^[a-z][a-z0-9-]{0,47}$/);
export const findingId = z.string().regex(/^f_[a-f0-9]{32}$/);

export const finding = z.strictObject({
  id: findingId,
  module: moduleId,
  kind: z.enum(["file", "directory", "tool"]),
  /** Null when the Mac could not measure it. Never reported as zero. */
  bytes: bytes.nullable(),
  action: z.enum(["trash", "delete", "tool", "removeDownload"]),
  needsReview: z.boolean(),
});

export const scanReport = z.strictObject({
  kind: z.literal("scan"),
  modulesScanned: z.array(moduleId).max(100),
  /** Modules that could not be scanned. Not empty means partial coverage. */
  modulesFailed: z.array(moduleId).max(100),
  fullDiskAccess: z.boolean(),
  totalFindings: count,
  totalBytes: bytes,
  retained: count,
  /** The largest findings first. Shorter than totalFindings when cut off. */
  findings: z.array(finding).max(MAX_FINDINGS),
  disk: z.strictObject({ totalBytes: bytes, freeBytes: bytes }),
});

export const cleanupReceipt = z.strictObject({
  kind: z.literal("cleanup"),
  outcome: z.enum(["completed", "failed", "declined", "stale", "refused", "interrupted"]),
  removed: count,
  skipped: count,
  failed: count,
  removedBytes: bytes,
});

export const jobResult = z.discriminatedUnion("kind", [scanReport, cleanupReceipt]);

export const scanParams = z.strictObject({ modules: z.array(moduleId).min(1).max(40).optional() });
export const cleanupParams = z.strictObject({
  scanId: z.uuid(),
  findingIds: z.array(findingId).min(1).max(MAX_FINDINGS),
});

export type ScanReport = z.infer<typeof scanReport>;
export type CleanupReceipt = z.infer<typeof cleanupReceipt>;
export type JobResult = z.infer<typeof jobResult>;
