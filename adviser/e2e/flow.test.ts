import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { expect, test } from "bun:test";
import { createHash, createHmac, randomBytes } from "node:crypto";
import { db } from "../src/lib/db";
import { env, HELPER_RESOURCE, MCP_RESOURCE } from "../src/lib/env";
import { HELPER_CLIENT_ID } from "../src/lib/scopes";

const origin = env.ADVISER_ORIGIN;
const api = `${origin}/api/auth`;
const redirect = "http://127.0.0.1:9999/callback";
const form = (values: Record<string, string>) => ({
  method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" }, body: new URLSearchParams(values),
});
const post = (body: unknown, headers: Record<string, string> = {}) => ({
  method: "POST", headers: { "content-type": "application/json", origin, ...headers }, body: JSON.stringify(body),
});

/** Stands in for GitHub: a signed session cookie for a stored user. */
async function signIn(id: string) {
  const now = new Date();
  const token = randomBytes(24).toString("hex");
  await db.user.create({ data: { id, name: id, email: `${id}@example.test`, emailVerified: true, createdAt: now, updatedAt: now } });
  await db.session.create({ data: { id: `s-${id}`, token, userId: id, expiresAt: new Date(+now + 3.6e6), createdAt: now, updatedAt: now } });
  const signature = createHmac("sha256", env.BETTER_AUTH_SECRET).update(token).digest("base64");
  return `better-auth.session_token=${encodeURIComponent(`${token}.${signature}`)}`;
}

async function register(scope?: string) {
  return fetch(`${api}/oauth2/register`, post({
    client_name: "Test assistant", application_type: "native", redirect_uris: [redirect], token_endpoint_auth_method: "none",
    grant_types: ["authorization_code", "refresh_token"], response_types: ["code"], ...(scope ? { scope } : {}),
  }));
}

async function assistantToken(cookie: string, scope: string) {
  const { client_id, error_description } = await (await register()).json();
  expect(error_description).toBeUndefined();
  const verifier = randomBytes(32).toString("base64url");
  const query = new URLSearchParams({
    client_id, redirect_uri: redirect, response_type: "code", scope, state: "s", resource: MCP_RESOURCE,
    code_challenge: createHash("sha256").update(verifier).digest("base64url"), code_challenge_method: "S256",
  });
  const authorize = await fetch(`${api}/oauth2/authorize?${query}`, { headers: { cookie }, redirect: "manual" });
  const consentUrl = new URL(authorize.headers.get("location")!, origin);
  expect({ page: consentUrl.pathname, error: consentUrl.searchParams.get("error_description") }).toEqual({ page: "/consent", error: null });
  const consent = await (await fetch(`${api}/oauth2/consent`, post({ accept: true, oauth_query: consentUrl.search.slice(1) }, { cookie }))).json();
  const code = new URL(consent.url).searchParams.get("code")!;
  const token = await (await fetch(`${api}/oauth2/token`, form({
    grant_type: "authorization_code", code, client_id, redirect_uri: redirect, code_verifier: verifier, resource: MCP_RESOURCE,
  }))).json();
  expect(token.access_token).toBeString();
  return token.access_token as string;
}

async function helperToken(cookie: string) {
  const start = await (await fetch(`${api}/device/code`, post({
    client_id: HELPER_CLIENT_ID, scope: "offline_access macsweep:helper", resource: HELPER_RESOURCE,
  }))).json();
  expect(start.user_code).toBeString();
  const poll = () => fetch(`${api}/oauth2/token`, form({
    grant_type: "urn:ietf:params:oauth:grant-type:device_code", device_code: start.device_code, client_id: HELPER_CLIENT_ID,
  }));
  expect((await (await poll()).json()).error).toBe("authorization_pending");
  await fetch(`${api}/device?user_code=${start.user_code}`, { headers: { cookie } });
  const approved = await fetch(`${api}/device/approve`, post({ userCode: start.user_code }, { cookie }));
  expect(approved.status).toBe(200);
  await Bun.sleep((start.interval ?? 5) * 1000 + 200);
  const token = await (await poll()).json();
  expect(token.access_token).toBeString();
  expect(token.refresh_token).toBeString();
  expect((await (await poll()).json()).error).toBeString(); // a code works once
  return token.access_token as string;
}

async function connect(token: string) {
  const client = new Client({ name: "e2e", version: "1.0.0" });
  await client.connect(new StreamableHTTPClientTransport(new URL(MCP_RESOURCE), {
    requestInit: { headers: { authorization: `Bearer ${token}` } },
  }));
  return async (name: string, args: Record<string, unknown> = {}) => {
    const result = await client.callTool({ name, arguments: args });
    const text = (result.content as { text: string }[])[0]!.text;
    return result.isError ? { error: text } : JSON.parse(text);
  };
}

test("pair, scan, request, receipt; and no token works where it should not", async () => {
  const cookie = await signIn("alice");
  const [assistant, readOnly, helper] = await Promise.all([
    assistantToken(cookie, "macsweep:scan macsweep:cleanup offline_access"),
    assistantToken(cookie, "macsweep:scan"),
    helperToken(cookie),
  ]);

  // An assistant can't register for the helper's scope, and tokens don't cross over.
  expect((await register("macsweep:helper")).ok).toBe(false);
  const challenge = await fetch(MCP_RESOURCE, post({}));
  expect(challenge.status).toBe(401);
  const metadataUrl = challenge.headers.get("www-authenticate")!.match(/resource_metadata="([^"]+)"/)![1]!;
  expect((await (await fetch(metadataUrl)).json()).resource).toBe(MCP_RESOURCE);
  expect((await fetch(MCP_RESOURCE, post({}, { authorization: `Bearer ${helper}` }))).status).toBe(401);
  expect((await fetch(`${HELPER_RESOURCE}/devices`, post({ name: "x" }, { authorization: `Bearer ${assistant}` }))).status).toBe(401);

  const bearer = { authorization: `Bearer ${helper}` };
  const mac = await (await fetch(`${HELPER_RESOURCE}/devices`, post({ name: "Alice's Mac" }, bearer))).json();
  const asMac = { ...bearer, "x-macsweep-device": mac.macId, "x-macsweep-secret": mac.secret };
  const next = () => fetch(`${HELPER_RESOURCE}/jobs/next`, post({}, asMac));
  const finish = (id: string, body: object) =>
    fetch(`${HELPER_RESOURCE}/jobs/${id}/result`, { ...post(body, asMac), method: "PUT" });
  expect((await next()).status).toBe(204);
  expect((await fetch(`${HELPER_RESOURCE}/jobs/next`, post({}, { ...asMac, "x-macsweep-secret": "wrong" }))).status).toBe(404);

  const call = await connect(assistant);
  const { macs } = await call("macsweep_list_macs");
  expect(macs).toMatchObject([{ macId: mac.macId, name: "Alice's Mac" }]);
  const scan = await call("macsweep_request_scan", { macId: mac.macId });
  const job = await (await next()).json();
  expect(job).toEqual({ id: scan.jobId, kind: "scan", params: {} });

  const findingId = `f_${"a".repeat(32)}`;
  const report = {
    kind: "scan", modulesScanned: ["system-cache"], modulesFailed: [], fullDiskAccess: true, totalFindings: 1, totalBytes: 5,
    retained: 0, disk: { totalBytes: 10, freeBytes: 1 },
    findings: [{ id: findingId, module: "system-cache", kind: "directory", bytes: 5, action: "trash", needsReview: false }],
  };
  const leak = await finish(job.id, { ...report, path: "/Users/SECRET" });
  expect(leak.status).toBe(400);
  expect(await leak.text()).not.toContain("SECRET");
  expect((await finish(job.id, report)).status).toBe(200);
  expect((await call("macsweep_get_job", { jobId: job.id })).result.findings[0].id).toBe(findingId);

  const wanted = { macId: mac.macId, scanId: job.id, findingIds: [findingId] };
  expect((await (await connect(readOnly))("macsweep_request_cleanup", wanted)).error).toContain("not granted");
  const cleanup = await call("macsweep_request_cleanup", wanted);
  const cleanupJob = await (await next()).json();
  expect(cleanupJob).toEqual({ id: cleanup.jobId, kind: "cleanup", params: { scanId: job.id, findingIds: [findingId] } });
  await finish(cleanup.jobId, { kind: "cleanup", outcome: "declined", removed: 0, skipped: 0, failed: 0, removedBytes: 0 });
  expect((await call("macsweep_get_job", { jobId: cleanup.jobId })).result.outcome).toBe("declined");

  // Another account sees nothing.
  const mallory = await connect(await assistantToken(await signIn("mallory"), "macsweep:scan macsweep:cleanup"));
  expect((await mallory("macsweep_list_macs")).macs).toEqual([]);
  expect((await mallory("macsweep_get_job", { jobId: job.id })).error).toBeString();
  expect((await mallory("macsweep_request_scan", { macId: mac.macId })).error).toBeString();
  expect((await mallory("macsweep_unpair_mac", { macId: mac.macId })).error).toBeString();

  await call("macsweep_unpair_mac", { macId: mac.macId });
  expect((await next()).status).toBe(404);
  await db.$disconnect();
}, 40_000);
