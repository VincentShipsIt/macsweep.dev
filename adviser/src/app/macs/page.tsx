import { revalidatePath } from "next/cache";
import { headers } from "next/headers";
import { redirect } from "next/navigation";
import { auth } from "../../lib/auth";
import { jobs } from "../../lib/service";

async function currentUser() {
  const session = await auth.api.getSession({ headers: await headers() });
  if (!session) redirect("/login?next=/macs");
  return session.user.id;
}

async function unpair(form: FormData) {
  "use server";
  await jobs.revoke(await currentUser(), String(form.get("macId")));
  revalidatePath("/macs");
}

export default async function Macs() {
  const macs = await jobs.devices(await currentUser());
  return (
    <>
      <h1>Your paired Macs</h1>
      {macs.length === 0 && <p>None yet. Run <code>macsweep helper pair</code> in Terminal.</p>}
      <ul className="macs">
        {macs.map((mac) => (
          <li key={mac.id}>
            <span><strong>{mac.name}</strong><br />{mac.lastSeenAt
              ? `Last seen ${mac.lastSeenAt.toISOString().slice(0, 16).replace("T", " ")} UTC`
              : <>Not connected yet. Run <code>macsweep helper run</code> in Terminal.</>}</span>
            <form action={unpair}><input type="hidden" name="macId" value={mac.id} /><button>Unpair</button></form>
          </li>
        ))}
      </ul>
    </>
  );
}
