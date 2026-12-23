import { requireMcpAuth } from "@better-auth/mcp";
import { createMcpHandler } from "@modelcontextprotocol/server";
import { auth } from "../../lib/auth";
import { MCP_RESOURCE } from "../../lib/env";
import { buildMcpServer } from "../../lib/mcp-server";
import { SCOPE_CLEANUP, SCOPE_SCAN } from "../../lib/scopes";
import { jobs } from "../../lib/service";

export const POST = requireMcpAuth(
  auth,
  (request, claims) => {
    const scopes = new Set(String(claims.scope ?? "").split(" "));
    return createMcpHandler(() => buildMcpServer(jobs, claims.sub!, scopes)).fetch(request);
  },
  { resource: MCP_RESOURCE, requiredScopes: [SCOPE_SCAN], challengeScopes: [SCOPE_SCAN, SCOPE_CLEANUP, "offline_access"] },
);
