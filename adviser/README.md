# MacSweep adviser

The hosted MCP server behind `mcp.macsweep.dev`. An assistant asks a paired Mac for a scan, explains the result, and can ask for a cleanup. The Mac does the work through `macsweep helper`.

## What it can and can't do

- **The Mac decides.** A cleanup request only names findings from one earlier scan. The helper scans again, shows the real files and cleans only after a person says yes there or in the app.
- **No paths leave the Mac.** Reports hold categories, sizes and opaque IDs. The server refuses any other field.
- **Tokens don't cross.** Assistants and Macs get tokens for different audiences and scopes. A Mac also proves a secret made when it was paired.
- **Cleanups run once.** A cleanup that loses contact is marked interrupted and is never handed out again. Its receipt is still accepted later.
- **Results are short-lived.** They stop being readable after 24 hours, and a daily job deletes them.

## Run it

```bash
bun install
bun run build          # needs the variables in .env.example
bun run test           # job rules, on a throwaway Postgres
bun run e2e            # sign-in, pairing and MCP over HTTP, on the built server
WITH_HELPER=1 bun run e2e   # also the real Swift helper; run `swift build --package-path ../MacSweep --build-tests` first
```

`bun run test` and `bun run e2e` need the Postgres binaries on `PATH`. They never use `DATABASE_URL`.
