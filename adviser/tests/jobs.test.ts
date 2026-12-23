import { PrismaPg } from "@prisma/adapter-pg";
import { afterAll, beforeEach, expect, test } from "bun:test";
import { PrismaClient } from "../src/generated/prisma/client";
import { CLEANUP_LEASE_MS, JOB_LIFETIME_MS, JobService, MAX_OPEN_JOBS, SCAN_LEASE_MS } from "../src/lib/jobs";

const db = new PrismaClient({ adapter: new PrismaPg({ connectionString: process.env.DATABASE_URL! }) });
let clock = new Date();
const jobs = new JobService(db, () => clock);
const advance = (ms: number) => { clock = new Date(clock.getTime() + ms); };
const id = (n: number) => `f_${n.toString(16).padStart(32, "0")}`;
const report = (extra: object = {}) => ({
  kind: "scan", modulesScanned: ["system-cache"], modulesFailed: ["docker"], fullDiskAccess: false,
  totalFindings: 2, totalBytes: 30, retained: 1, disk: { totalBytes: 100, freeBytes: 10 },
  findings: [1, 2].map((n) => ({
    id: id(n), module: "system-cache", kind: "directory", bytes: n === 1 ? 30 : null, action: "trash", needsReview: false,
  })), ...extra,
});
const receipt = (extra: object = {}) =>
  JSON.stringify({ kind: "cleanup", outcome: "completed", removed: 1, skipped: 0, failed: 0, removedBytes: 30, ...extra });
const code = async (work: Promise<unknown>) => work.then(() => "ok", (error) => error.code ?? String(error));

async function mac(user: string) {
  await db.user.upsert({
    where: { id: user }, update: {},
    create: { id: user, name: user, email: `${user}@example.test`, emailVerified: true, createdAt: clock, updatedAt: clock },
  });
  return jobs.pair(user, "Test Mac");
}
async function scanned(user: string) {
  const { device } = await mac(user);
  const scan = await jobs.requestScan(user, device.id, {});
  await jobs.lease(device);
  await jobs.finish(device, scan.id, JSON.stringify(report()));
  return { device, scan };
}

beforeEach(async () => { clock = new Date(); await db.user.deleteMany(); });
afterAll(() => db.$disconnect());

test("scan, choose, clean and receipt", async () => {
  const { device, scan } = await scanned("a");
  expect((await jobs.latestScan("a", device.id))?.report.findings).toHaveLength(2);
  const cleanup = await jobs.requestCleanup("a", device.id, { scanId: scan.id, findingIds: [id(1), id(1)] });
  expect(cleanup.params).toEqual({ scanId: scan.id, findingIds: [id(1)] });
  expect((await jobs.lease(device))?.id).toBe(cleanup.id);
  await jobs.finish(device, cleanup.id, receipt());
  expect((await jobs.job("a", cleanup.id)).state).toBe("finished");
});

test("reports with paths, names, errors or unknown fields are refused", async () => {
  const { device } = await mac("a");
  const scan = await jobs.requestScan("a", device.id, {});
  await jobs.lease(device);
  const base = report().findings[0]!;
  const leaks = [
    { error: "/Users/SECRET" }, { modulesFailed: ["/Users/SECRET"] }, { modulesFailed: ["Secret App"] },
    { findings: [{ ...base, path: "/Users/SECRET" }] }, { findings: [{ ...base, id: "/Users/SECRET" }] },
  ];
  for (const leak of leaks) {
    const error = await jobs.finish(device, scan.id, JSON.stringify(report(leak))).catch((e) => e);
    expect(error.code).toBe("invalid");
    expect(error.message).not.toContain("SECRET");
  }
  expect(await code(jobs.finish(device, scan.id, " ".repeat(300_000)))).toBe("too_large");
  expect(await code(jobs.finish(device, scan.id, "{"))).toBe("invalid");
  expect((await jobs.job("a", scan.id)).result).toBeNull();
});

test("another user or Mac cannot see or touch a job", async () => {
  const { device, scan } = await scanned("a");
  const other = await mac("b");
  const second = await jobs.pair("a", "Second");
  expect(await code(jobs.job("b", scan.id))).toBe("not_found");
  expect(await code(jobs.requestScan("b", device.id, {}))).toBe("not_found");
  expect(await code(jobs.revoke("b", device.id))).toBe("not_found");
  expect(await jobs.latestScan("b", device.id)).toBeNull();
  expect(await code(jobs.finish(other.device, scan.id, JSON.stringify(report())))).toBe("not_found");
  expect(await code(jobs.requestCleanup("a", second.device.id, { scanId: scan.id, findingIds: [id(1)] }))).toBe("not_found");
  expect(await code(jobs.authenticate("b", device.id, "x"))).toBe("not_paired");
  expect(await code(jobs.authenticate("b", second.device.id, second.secret))).toBe("not_paired");
  expect(await code(jobs.authenticate("a", second.device.id, second.secret))).toBe("ok");
});

test("a cleanup cannot name findings outside its scan, or use an expired scan", async () => {
  const { device, scan } = await scanned("a");
  for (const findingIds of [[id(9)], [id(1), id(9)], []]) {
    expect(await code(jobs.requestCleanup("a", device.id, { scanId: scan.id, findingIds }))).toBe("invalid");
  }
  expect(await code(jobs.requestCleanup("a", device.id, { scanId: scan.id, findingIds: [id(1)], path: "/" }))).toBe("invalid");
  advance(JOB_LIFETIME_MS);
  expect(await code(jobs.requestCleanup("a", device.id, { scanId: scan.id, findingIds: [id(1)] }))).toBe("stale_scan");
});

test("a lost cleanup is never handed out again, and its late receipt counts once", async () => {
  const { device, scan } = await scanned("a");
  const cleanup = await jobs.requestCleanup("a", device.id, { scanId: scan.id, findingIds: [id(1)] });
  await jobs.lease(device);
  advance(CLEANUP_LEASE_MS);
  expect(await jobs.lease(device)).toBeNull();
  expect((await jobs.job("a", cleanup.id)).state).toBe("interrupted");
  await jobs.finish(device, cleanup.id, receipt());
  await jobs.finish(device, cleanup.id, receipt({ removed: 99 }));
  expect((await jobs.job("a", cleanup.id)).result).toMatchObject({ removed: 1 });
});

test("a lost scan is offered once more, then given up", async () => {
  const { device } = await mac("a");
  const scan = await jobs.requestScan("a", device.id, {});
  await jobs.lease(device);
  advance(SCAN_LEASE_MS);
  expect((await jobs.lease(device))?.id).toBe(scan.id);
  advance(SCAN_LEASE_MS);
  expect(await jobs.lease(device)).toBeNull();
  expect((await jobs.job("a", scan.id)).state).toBe("interrupted");
});

test("revoking stops the Mac and cancels what was waiting", async () => {
  const { device, secret } = await mac("a");
  const scan = await jobs.requestScan("a", device.id, {});
  await jobs.revoke("a", device.id);
  expect(await code(jobs.authenticate("a", device.id, secret))).toBe("not_paired");
  expect(await code(jobs.requestScan("a", device.id, {}))).toBe("not_found");
  expect((await jobs.job("a", scan.id)).state).toBe("cancelled");
});

test("parallel calls cannot share a job or pass the limit", async () => {
  const { device } = await mac("a");
  const made = await Promise.all(Array.from({ length: 8 }, () => code(jobs.requestScan("a", device.id, {}))));
  expect(made.filter((result) => result === "ok")).toHaveLength(MAX_OPEN_JOBS);
  const leased = (await Promise.all(Array.from({ length: 6 }, () => jobs.lease(device)))).filter(Boolean);
  expect(new Set(leased.map((job) => job!.id)).size).toBe(leased.length);
});

test("purge removes results after a day", async () => {
  const { scan } = await scanned("a");
  expect(await jobs.purge()).toBe(0);
  advance(JOB_LIFETIME_MS);
  expect(await jobs.purge()).toBe(1);
  expect(await code(jobs.job("a", scan.id))).toBe("not_found");
});

test("purge removes a job its Mac abandoned, but not one still in progress", async () => {
  const { device } = await mac("a");
  await jobs.requestScan("a", device.id, {});
  advance(JOB_LIFETIME_MS - 1000);
  await jobs.lease(device);
  advance(2000);
  expect(await jobs.purge()).toBe(0);
  advance(SCAN_LEASE_MS);
  expect(await jobs.purge()).toBe(1);
});

test("a receipt sent again after its job expired is still acknowledged", async () => {
  const { device, scan } = await scanned("a");
  advance(JOB_LIFETIME_MS);
  expect((await jobs.job("a", scan.id)).state).toBe("expired");
  expect((await jobs.finish(device, scan.id, JSON.stringify(report()))).state).toBe("expired");
});
