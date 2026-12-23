import { requireMcpAuth } from "@better-auth/mcp";
import { auth } from "../../../../lib/auth";
import { HELPER_RESOURCE } from "../../../../lib/env";
import { handleHelper } from "../../../../lib/helper-api";
import { SCOPE_HELPER } from "../../../../lib/scopes";
import { jobs } from "../../../../lib/service";

const handler = requireMcpAuth(
  auth,
  (request, claims) => {
    const path = new URL(request.url).pathname.replace("/api/helper/", "").split("/");
    return handleHelper(jobs, claims.sub!, request, path);
  },
  { resource: HELPER_RESOURCE, requiredScopes: [SCOPE_HELPER] },
);

export { handler as DELETE, handler as POST, handler as PUT };
