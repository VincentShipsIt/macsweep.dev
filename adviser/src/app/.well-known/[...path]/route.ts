import { auth } from "../../../lib/auth";

/** OAuth discovery for assistants, answered by the auth library. */
export const GET = (request: Request) => auth.handler(request);
