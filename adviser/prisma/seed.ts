import { DEVICE_CODE_GRANT_TYPE } from "@better-auth/oauth-provider";
import { auth } from "../src/lib/auth";
import { db } from "../src/lib/db";
import { HELPER_RESOURCE } from "../src/lib/env";
import { HELPER_CLIENT_ID, HELPER_SCOPES } from "../src/lib/scopes";

// Creates the resources from the auth config, then the Mac helper's client:
// public, device pairing only, and linked to the helper API alone.
await auth.$context;
const now = new Date();
const client = {
  name: "MacSweep helper",
  scopes: HELPER_SCOPES,
  grantTypes: [DEVICE_CODE_GRANT_TYPE, "refresh_token"],
  responseTypes: [],
  redirectUris: [],
  tokenEndpointAuthMethod: "none",
  applicationType: "native",
  updatedAt: now,
};
await db.oauthClient.upsert({
  where: { clientId: HELPER_CLIENT_ID },
  update: client,
  create: { id: HELPER_CLIENT_ID, clientId: HELPER_CLIENT_ID, createdAt: now, ...client },
});
const resource = await db.oauthResource.upsert({
  where: { identifier: HELPER_RESOURCE },
  update: { allowedScopes: HELPER_SCOPES },
  create: { id: "macsweep-helper-api", identifier: HELPER_RESOURCE, name: "MacSweep helper", allowedScopes: HELPER_SCOPES, createdAt: now, updatedAt: now },
});
const link = { clientId: HELPER_CLIENT_ID, resourceId: resource.identifier };
if (!(await db.oauthClientResource.findFirst({ where: link }))) {
  await db.oauthClientResource.create({ data: { id: "macsweep-helper-link", createdAt: now, ...link } });
}
await db.$disconnect();
