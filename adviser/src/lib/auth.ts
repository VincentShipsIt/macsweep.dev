import { cimd } from "@better-auth/cimd";
import { fetchClientMetadataResource } from "@better-auth/cimd/node";
import { mcp } from "@better-auth/mcp";
import { oauthDeviceAuthorization } from "@better-auth/oauth-provider";
import { betterAuth } from "better-auth";
import { prismaAdapter } from "better-auth/adapters/prisma";
import { jwt } from "better-auth/plugins";
import { db } from "./db";
import { env, HELPER_RESOURCE, MCP_RESOURCE } from "./env";
import { SCOPE_CLEANUP, SCOPE_HELPER, SCOPE_SCAN } from "./scopes";

export const auth = betterAuth({
  baseURL: env.ADVISER_ORIGIN,
  secret: env.BETTER_AUTH_SECRET,
  database: prismaAdapter(db, { provider: "postgresql" }),
  socialProviders: {
    github: { clientId: env.GITHUB_CLIENT_ID, clientSecret: env.GITHUB_CLIENT_SECRET },
  },
  rateLimit: { enabled: true, storage: "database" },
  plugins: [
    jwt(),
    mcp({
      loginPage: "/login",
      consentPage: "/consent",
      resource: MCP_RESOURCE,
      resources: [HELPER_RESOURCE],
      scopes: ["openid", "offline_access", SCOPE_SCAN, SCOPE_CLEANUP, SCOPE_HELPER],
    }),
    cimd({ fetchClientMetadataResource, metadataProfile: "mcp-2026-07-28" }),
    oauthDeviceAuthorization({ verificationUri: "/device" }),
  ],
});
