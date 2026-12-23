import * as z from "zod";
import { MAX_REPORT_BYTES } from "./contract";
import { JobError, type JobErrorCode, type JobService } from "./jobs";

const STATUS: Record<JobErrorCode, number> = {
  not_found: 404, not_paired: 401, device_limit: 409, too_many_jobs: 429, invalid: 400, stale_scan: 409, not_leased: 409, too_large: 413,
};
const pairBody = z.strictObject({ name: z.string().trim().min(1).max(60) });

/**
 * What the Mac helper calls, after its token was verified:
 *   POST   devices               pair this Mac
 *   DELETE devices/self          unpair it
 *   POST   jobs/next             take the next request, or 204
 *   PUT    jobs/<id>/result      send the report or receipt
 */
export async function handleHelper(jobs: JobService, userId: string, request: Request, path: string[]) {
  const route = `${request.method} ${path.join("/")}`;
  try {
    if (route === "POST devices") {
      const body = pairBody.safeParse(await readJson(request));
      if (!body.success) throw new JobError("invalid", "Send a name for this Mac.");
      const { device, secret } = await jobs.pair(userId, body.data.name);
      return Response.json({ macId: device.id, secret }, { status: 201 });
    }
    const device = await jobs.authenticate(
      userId,
      request.headers.get("x-macsweep-device") ?? "",
      request.headers.get("x-macsweep-secret") ?? "",
    );
    if (route === "DELETE devices/self") {
      await jobs.revoke(userId, device.id);
      return new Response(null, { status: 204 });
    }
    if (route === "POST jobs/next") {
      const job = await jobs.lease(device);
      if (!job) return new Response(null, { status: 204 });
      return Response.json({ id: job.id, kind: job.kind, params: job.params });
    }
    if (request.method === "PUT" && path[0] === "jobs" && path[2] === "result" && path.length === 3) {
      const job = await jobs.finish(device, z.uuid().parse(path[1]), await readBody(request));
      return Response.json({ id: job.id, state: job.state });
    }
    return Response.json({ error: "not_found" }, { status: 404 });
  } catch (error) {
    if (error instanceof JobError) {
      return Response.json({ error: error.code, message: error.message }, { status: STATUS[error.code] });
    }
    if (error instanceof z.ZodError) return Response.json({ error: "invalid" }, { status: 400 });
    console.error("helper request failed", error instanceof Error ? error.name : "unknown");
    return Response.json({ error: "server_error" }, { status: 500 });
  }
}

/** Stops reading at the limit instead of trusting Content-Length. */
async function readBody(request: Request): Promise<string> {
  const chunks: Uint8Array[] = [];
  let size = 0;
  for await (const chunk of request.body ?? []) {
    size += chunk.byteLength;
    if (size > MAX_REPORT_BYTES) throw new JobError("too_large", "The report is too large.");
    chunks.push(chunk);
  }
  return Buffer.concat(chunks).toString("utf8");
}

async function readJson(request: Request): Promise<unknown> {
  try {
    return JSON.parse(await readBody(request));
  } catch (error) {
    if (error instanceof JobError) throw error;
    return null;
  }
}
