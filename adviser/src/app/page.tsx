import { MCP_RESOURCE } from "../lib/env";

export const dynamic = "force-dynamic";

export default function Home() {
  return (
    <>
      <h1>Ask your assistant what is filling your Mac</h1>
      <p>Connect an MCP assistant to <code>{MCP_RESOURCE}</code>, then pair your Mac with <code>macsweep helper pair</code>.</p>
      <p>The assistant sees categories and sizes, never file names or paths. Nothing is removed until you approve it on your Mac.</p>
      <p><a href="/macs">Your paired Macs</a></p>
    </>
  );
}
