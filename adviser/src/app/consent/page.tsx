"use client";
import { useEffect, useState } from "react";
import { authClient } from "../../lib/auth-client";

const MEANING: Record<string, string> = {
  "macsweep:scan": "Ask your paired Macs to scan, and read categories and sizes",
  "macsweep:cleanup": "Ask you to review a cleanup. Only you can approve it, on your Mac",
  offline_access: "Stay connected until you disconnect it",
};

export default function Consent() {
  const [query, setQuery] = useState<URLSearchParams>();
  const [name, setName] = useState<string>();
  const [error, setError] = useState("");
  useEffect(() => {
    const params = new URLSearchParams(location.search);
    setQuery(params);
    const clientId = params.get("client_id");
    if (clientId) authClient.oauth2.publicClient({ query: { client_id: clientId } }).then((r) => setName(r.data?.client_name));
  }, []);
  async function answer(accept: boolean) {
    const result = await authClient.oauth2.consent({ accept });
    if (result.data?.url) location.href = result.data.url;
    else setError("This request is no longer valid. Start again from your assistant.");
  }
  const scopes = (query?.get("scope") ?? "").split(" ").filter((scope) => MEANING[scope]);
  const target = query?.get("redirect_uri");
  return (
    <>
      <h1>Connect {name ? `“${name}”` : "an assistant"} to MacSweep?</h1>
      {target && <p>It will return to <strong>{new URL(target).host || target}</strong>. The name above is chosen by the assistant, so check this address.</p>}
      <p>It will be able to:</p>
      <ul>{scopes.map((scope) => <li key={scope}>{MEANING[scope]}</li>)}</ul>
      <div className="row">
        <button className="primary" onClick={() => answer(true)}>Connect</button>
        <button onClick={() => answer(false)}>Cancel</button>
      </div>
      {error && <p role="alert" className="error">{error}</p>}
    </>
  );
}
