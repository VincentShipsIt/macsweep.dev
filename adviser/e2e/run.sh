#!/usr/bin/env bash
# Full flow against the built server and a throwaway database.
set -euo pipefail
export ADVISER_ORIGIN=http://localhost:3040 BETTER_AUTH_SECRET="$(openssl rand -hex 32)"
export GITHUB_CLIENT_ID=e2e GITHUB_CLIENT_SECRET=e2e
bunx prisma migrate deploy >/dev/null
bun prisma/seed.ts
bunx next start -p 3040 > "${E2E_LOG:-/dev/null}" 2>&1 &
trap 'kill $! 2>/dev/null || true' EXIT
for _ in {1..50}; do curl -sf -o /dev/null http://localhost:3040/login && break; sleep 0.2; done
bun test ./e2e
[[ -z "${WITH_HELPER:-}" ]] || bun e2e/helper.ts
