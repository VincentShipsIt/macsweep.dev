"use client";
import { useState } from "react";
import { authClient } from "../../lib/auth-client";

export default function Login() {
  const [error, setError] = useState("");
  async function signIn() {
    const query = new URLSearchParams(location.search);
    const next = query.get("next");
    // Only our own pages. An OAuth request returns through the auth server.
    const callbackURL = next && /^\/(device|macs)(\?|$)/.test(next) ? next : "/macs";
    const result = await authClient.signIn.social({ provider: "github", callbackURL });
    if (result.error) setError("GitHub sign-in did not start. Try again.");
  }
  return (
    <>
      <h1>Sign in to MacSweep adviser</h1>
      <p>We use your GitHub account only to know which Macs are yours.</p>
      <div className="row"><button className="primary" onClick={signIn}>Continue with GitHub</button></div>
      {error && <p role="alert" className="error">{error}</p>}
    </>
  );
}
