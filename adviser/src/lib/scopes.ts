/** Read disk reports and ask a paired Mac to scan. */
export const SCOPE_SCAN = "macsweep:scan";
/** Ask the person at the Mac to review a cleanup. Never approves one. */
export const SCOPE_CLEANUP = "macsweep:cleanup";
/** Held only by the Mac helper. */
export const SCOPE_HELPER = "macsweep:helper";

export const ASSISTANT_SCOPES = ["openid", "offline_access", SCOPE_SCAN, SCOPE_CLEANUP];
export const HELPER_SCOPES = ["openid", "offline_access", SCOPE_HELPER];
/** The Mac helper's public OAuth client, created by `prisma/seed.ts`. */
export const HELPER_CLIENT_ID = "macsweep-helper";
