import { createHmac, randomBytes } from "node:crypto";
import { db } from "../src/lib/db";
import { env } from "../src/lib/env";

/** Stands in for GitHub: a signed session cookie for a stored user. */
export async function signIn(id: string) {
  const now = new Date();
  const token = randomBytes(24).toString("hex");
  await db.user.create({ data: { id, name: id, email: `${id}@example.test`, emailVerified: true, createdAt: now, updatedAt: now } });
  await db.session.create({ data: { id: `s-${id}`, token, userId: id, expiresAt: new Date(+now + 3.6e6), createdAt: now, updatedAt: now } });
  const signature = createHmac("sha256", env.BETTER_AUTH_SECRET).update(token).digest("base64");
  return `better-auth.session_token=${encodeURIComponent(`${token}.${signature}`)}`;
}
