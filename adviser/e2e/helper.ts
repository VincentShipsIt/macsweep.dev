// Drives the real Swift helper against the running server. Needs Xcode.
import { strict as assert } from "node:assert";
import { db } from "../src/lib/db";
import { env } from "../src/lib/env";
import { JobService } from "../src/lib/jobs";
import { signIn } from "./session";

const jobs = new JobService(db);
const cookie = await signIn("swift");
const helper = Bun.spawn(["zsh", "../scripts/test.sh", "--skip-build", "--filter", "HostedHelperLiveTests"], {
  env: { ...process.env, MACSWEEP_ADVISER_URL: env.ADVISER_ORIGIN, MACSWEEP_ADVISER_COOKIE: cookie },
  stdout: "inherit", stderr: "inherit",
});
const until = async <T>(what: string, read: () => Promise<T | null | undefined | false>): Promise<T> => {
  for (let i = 0; i < 300; i++) {
    const value = await read();
    if (value) return value;
    await Bun.sleep(100);
  }
  throw new Error(`Timed out waiting for ${what}`);
};
try {
  const mac = await until("pairing", async () => (await jobs.devices("swift"))[0]);
  const scan = await jobs.requestScan("swift", mac.id, {});
  const { report } = await until("the scan", () => jobs.latestScan("swift", mac.id));
  assert.equal(report.totalFindings, 3);
  assert(!JSON.stringify(report).includes("SECRET"));
  const cleanup = await jobs.requestCleanup("swift", mac.id, { scanId: scan.id, findingIds: [report.findings[0]!.id] });
  const done = await until("the receipt", async () => {
    const job = await jobs.job("swift", cleanup.id);
    return job.state === "finished" && job;
  });
  assert.deepEqual(done.result, { kind: "cleanup", outcome: "completed", removed: 1, skipped: 0, failed: 0, removedBytes: 300 });
  assert.equal(await helper.exited, 0);
  assert.equal((await jobs.devices("swift")).length, 0);
  console.log("Swift helper and server agree.");
} finally {
  helper.kill();
  await db.$disconnect();
}
