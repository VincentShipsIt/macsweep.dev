import * as z from "zod";

const schema = z.object({
  DATABASE_URL: z.string().min(1),
  BETTER_AUTH_SECRET: z.string().min(32),
  /** Public origin, e.g. https://mcp.macsweep.dev. No trailing slash. */
  ADVISER_ORIGIN: z.url().transform((value) => new URL(value).origin),
  GITHUB_CLIENT_ID: z.string().min(1),
  GITHUB_CLIENT_SECRET: z.string().min(1),
});

export const env = schema.parse(process.env);

/** What an assistant's token is bound to. */
export const MCP_RESOURCE = `${env.ADVISER_ORIGIN}/mcp`;
/** What a paired Mac's token is bound to. Neither token works on the other. */
export const HELPER_RESOURCE = `${env.ADVISER_ORIGIN}/api/helper`;
