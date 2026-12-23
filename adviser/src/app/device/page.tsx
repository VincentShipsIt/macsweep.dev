"use client";
import { type FormEvent, useEffect, useState } from "react";
import { authClient } from "../../lib/auth-client";

export default function Device() {
  const [code, setCode] = useState("");
  const [step, setStep] = useState<"enter" | "confirm" | "paired" | "denied">("enter");
  const [error, setError] = useState("");
  useEffect(() => {
    const userCode = new URLSearchParams(location.search).get("user_code") ?? "";
    setCode(userCode);
    authClient.getSession().then((session) => {
      if (!session.data) location.href = `/login?next=${encodeURIComponent(`/device?user_code=${encodeURIComponent(userCode)}`)}`;
    });
  }, []);
  async function check(event: FormEvent) {
    event.preventDefault();
    const result = await authClient.device({ query: { user_code: code.trim() } });
    setError(result.error ? "That code is wrong or has expired. Run macsweep helper pair again." : "");
    if (!result.error) setStep("confirm");
  }
  async function decide(approve: boolean) {
    const result = approve
      ? await authClient.device.approve({ userCode: code.trim() })
      : await authClient.device.deny({ userCode: code.trim() });
    if (result.error) setError("That did not work. Run macsweep helper pair again.");
    else setStep(approve ? "paired" : "denied");
  }
  if (step === "paired") return <><h1>Your Mac is paired</h1><p>Go back to Terminal to finish.</p></>;
  if (step === "denied") return <><h1>Pairing cancelled</h1><p>Nothing was connected.</p></>;
  return (
    <>
      <h1>Pair a Mac</h1>
      {step === "enter" ? (
        <form onSubmit={check}>
          <label htmlFor="code">Code shown in Terminal</label>
          <div className="row">
            <input id="code" value={code} onChange={(e) => setCode(e.target.value)} autoComplete="off" autoCapitalize="characters" required />
            <button className="primary">Continue</button>
          </div>
        </form>
      ) : (
        <>
          <p>Is <strong>{code}</strong> the code in Terminal on your own Mac? Don&apos;t approve a code someone sent you.</p>
          <div className="row">
            <button className="primary" onClick={() => decide(true)}>Yes, pair this Mac</button>
            <button onClick={() => decide(false)}>No, cancel</button>
          </div>
        </>
      )}
      {error && <p role="alert" className="error">{error}</p>}
    </>
  );
}
