// Starts the "AI ticket" GitHub workflow when a Linear ticket becomes ready.
// Keep these in sync with the env block in .github/workflows/ai-ticket.yml
const TEAM = "AND";
const STATUS_READY = "todo";
const LABEL_READY = "low complexity";
const DISPATCH_URL =
  "https://api.github.com/repos/kosserin/next-proj/actions/workflows/ai-ticket.yml/dispatches";

interface Env {
  LINEAR_WEBHOOK_SECRET: string;
  GITHUB_TOKEN: string;
}

interface LinearEvent {
  action: string;
  type: string;
  webhookTimestamp: number;
  updatedFrom?: Record<string, unknown>;
  data: {
    identifier?: string;
    state?: { name: string };
    labels?: { name: string }[];
  };
}

async function isFromLinear(raw: string, signature: string, secret: string) {
  if (!/^[0-9a-f]{64}$/i.test(signature)) return false;
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["verify"],
  );
  const bytes = Uint8Array.from(signature.match(/../g)!, (h) => parseInt(h, 16));
  return crypto.subtle.verify("HMAC", key, bytes, enc.encode(raw));
}

// True when status or labels just changed and the ticket now matches both
function becameReady({ action, type, updatedFrom = {}, data }: LinearEvent) {
  if (type !== "Issue" || !data.identifier?.startsWith(`${TEAM}-`)) return false;

  const statusOrLabelsChanged = "stateId" in updatedFrom || "labelIds" in updatedFrom;
  const justChanged = action === "create" || (action === "update" && statusOrLabelsChanged);

  const isTodo = data.state?.name.toLowerCase() === STATUS_READY;
  const isLowComplexity = data.labels?.some((l) => l.name.toLowerCase() === LABEL_READY);

  return justChanged && isTodo && isLowComplexity;
}

const worker = {
  async fetch(req: Request, env: Env): Promise<Response> {
    if (req.method !== "POST") return new Response(null, { status: 405 });

    const raw = await req.text();
    const signature = req.headers.get("linear-signature") ?? "";
    if (!(await isFromLinear(raw, signature, env.LINEAR_WEBHOOK_SECRET)))
      return new Response("bad signature", { status: 401 });

    const event: LinearEvent = JSON.parse(raw);
    // Reject replays of old deliveries
    if (!(Math.abs(Date.now() - event.webhookTimestamp) <= 60_000))
      return new Response("stale", { status: 401 });

    if (!becameReady(event)) return new Response("ignored");

    const res = await fetch(DISPATCH_URL, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${env.GITHUB_TOKEN}`,
        Accept: "application/vnd.github+json",
        "User-Agent": "linear-bridge",
      },
      body: JSON.stringify({ ref: "main", inputs: { key: event.data.identifier } }),
    });
    if (!res.ok) {
      console.error(`GitHub dispatch failed: ${res.status} ${await res.text()}`);
      // Linear retries any non-200 response
      return new Response("dispatch failed", { status: 502 });
    }
    console.log(`Dispatched ${event.data.identifier}`);
    return new Response("dispatched");
  },
};

export default worker;
