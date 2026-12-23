import { McpServer } from "@modelcontextprotocol/server";
import * as z from "zod";
import type { Job } from "../generated/prisma/client";
import { cleanupParams, scanParams } from "./contract";
import { JobError, type JobService } from "./jobs";
import { KNOWLEDGE } from "./knowledge";
import { SCOPE_CLEANUP, SCOPE_SCAN } from "./scopes";

const NEXT_STEP: Record<Job["state"], string> = {
  queued: "Waiting for the Mac. The helper must be running: macsweep helper run.",
  leased: "The Mac is working on it, or waiting for the person. Check again in a minute.",
  finished: "Done.",
  interrupted: "The Mac lost contact. If this was a cleanup, some items may be gone. Scan again before anything else.",
  expired: "Expired after 24 hours. Start again with a scan.",
  cancelled: "Cancelled because the Mac was unpaired.",
};

const jobView = (job: Job) => ({
  jobId: job.id,
  kind: job.kind,
  state: job.state,
  result: job.state === "finished" ? job.result : null,
  nextStep: NEXT_STEP[job.state],
});

/** One server per request, bound to the user and scopes of a verified token. */
export function buildMcpServer(jobs: JobService, userId: string, scopes: ReadonlySet<string>): McpServer {
  const server = new McpServer({ name: "macsweep-adviser", version: "1.0.0" }, { instructions: KNOWLEDGE });
  const macId = z.uuid().describe("A macId from macsweep_list_macs.");

  const reply = async (scope: string, work: () => Promise<unknown>) => {
    if (!scopes.has(scope)) return failure(`This connection was not granted ${scope}.`);
    try {
      return { content: [{ type: "text" as const, text: JSON.stringify(await work()) }] };
    } catch (error) {
      if (error instanceof JobError) return failure(error.message);
      console.error("adviser tool failed", error instanceof Error ? error.name : "unknown");
      return failure("The service had a problem. Try again.");
    }
  };

  server.registerResource(
    "cleanup-guide",
    "macsweep://guide",
    { title: "How MacSweep cleans", mimeType: "text/markdown" },
    async (uri) => ({ contents: [{ uri: uri.href, mimeType: "text/markdown", text: KNOWLEDGE }] }),
  );

  server.registerTool(
    "macsweep_list_macs",
    { description: "List the Macs paired to this account.", inputSchema: z.object({}), annotations: { readOnlyHint: true } },
    () => reply(SCOPE_SCAN, async () => {
      const macs = await jobs.devices(userId);
      return {
        macs: macs.map((mac) => ({ macId: mac.id, name: mac.name, lastSeenAt: mac.lastSeenAt })),
        nextStep: macs.length ? "Request a scan." : "No Mac is paired. Ask the person to run: macsweep helper pair",
      };
    }),
  );

  server.registerTool(
    "macsweep_request_scan",
    {
      description: "Ask a paired Mac for a fresh read-only scan. Without modules it uses Smart Care. Removes nothing.",
      inputSchema: z.object({ macId, modules: scanParams.shape.modules }),
    },
    ({ macId, modules }) =>
      reply(SCOPE_SCAN, async () => jobView(await jobs.requestScan(userId, macId, modules ? { modules } : {}))),
  );

  server.registerTool(
    "macsweep_get_job",
    {
      description: "Read a scan's findings or a cleanup's receipt.",
      inputSchema: z.object({ jobId: z.uuid() }),
      annotations: { readOnlyHint: true },
    },
    ({ jobId }) => reply(SCOPE_SCAN, async () => jobView(await jobs.job(userId, jobId))),
  );

  server.registerTool(
    "macsweep_request_cleanup",
    {
      description:
        "Ask the person at the Mac to review chosen findings from one finished scan. Nothing is removed unless they approve on that Mac.",
      inputSchema: z.object({ macId, ...cleanupParams.shape }),
      annotations: { destructiveHint: true },
    },
    ({ macId, scanId, findingIds }) =>
      reply(SCOPE_CLEANUP, async () => jobView(await jobs.requestCleanup(userId, macId, { scanId, findingIds }))),
  );

  server.registerTool(
    "macsweep_unpair_mac",
    { description: "Unpair a Mac and cancel its waiting requests.", inputSchema: z.object({ macId }) },
    ({ macId }) => reply(SCOPE_SCAN, async () => {
      await jobs.revoke(userId, macId);
      return { unpaired: macId };
    }),
  );

  return server;
}

function failure(text: string) {
  return { isError: true, content: [{ type: "text" as const, text }] };
}
