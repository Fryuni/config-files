import { afterEach, expect, test } from "bun:test";
import { chmod, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const SCRIPT_PATH = resolve(import.meta.dir, "../common/scripts/send-hermes-credentials.mts");

const FAKE_CLI = String.raw`#!${process.execPath}
import { readFileSync, writeFileSync } from "node:fs";
import { basename } from "node:path";

const cmd = basename(Bun.argv[1]);
const args = Bun.argv.slice(2);
const statePath = process.env.TEST_CLI_STATE!;
const state = JSON.parse(readFileSync(statePath, "utf8"));
const stdinText = cmd === "gum" && args[0] === "filter" ? await Bun.stdin.text() : "";

state.calls.push({
  cmd,
  args,
  bwSession: process.env.BW_SESSION ?? null,
  hasUnlockEnv: Boolean(process.env.HERMES_BW_UNLOCK_PASSWORD),
  unlockEnvValue: process.env.HERMES_BW_UNLOCK_PASSWORD ?? null,
  ...(stdinText ? { stdinLines: stdinText.trim().split("\n").filter(Boolean) } : {}),
});

function finish(out?: unknown, code = 0, err?: string) {
  writeFileSync(statePath, JSON.stringify(state));
  if (err) console.error(err);
  if (out !== undefined) {
    console.log(typeof out === "string" ? out : JSON.stringify(out));
  }
  process.exit(code);
}

if (cmd === "bw") {
  if (args[0] === "status") {
    finish({ status: state.bwStatus });
  }
  if (args[0] === "unlock") {
    if (args.includes("--passwordenv") && process.env.HERMES_BW_UNLOCK_PASSWORD === state.masterPassword) {
      state.bwStatus = "unlocked";
      finish("minted-bw-session-token");
    }
    finish(undefined, 1, "Invalid master password: " + (process.env.HERMES_BW_UNLOCK_PASSWORD ?? ""));
  }
  if (args[0] === "sync") {
    if (state.syncFails) finish(undefined, 1, "network offline");
    finish("Syncing complete.");
  }
  if (args[0] === "list" && args[1] === "items") {
    if (state.bwStatus !== "unlocked" || !process.env.BW_SESSION) {
      finish(undefined, 1, "Vault is locked.");
    }
    finish(state.items);
  }
  finish(undefined, 1, "Unexpected bw args: " + args.join(" "));
}

if (cmd === "gum") {
  if (args[0] === "input") {
    const response = (state.gumInputs ?? []).shift();
    if (response === undefined) finish(undefined, 130);
    if (typeof response === "object" && response !== null && "exitCode" in response) {
      finish(response.stdout, response.exitCode);
    }
    finish(String(response));
  }
  if (args[0] === "filter") {
    const lines = stdinText.trim().split("\n").filter(Boolean);
    if (state.gumCancel) finish(undefined, 130);
    const patterns: string[] = state.gumFilterSelect ?? [];
    const matched = patterns.length
      ? lines.filter((line) => patterns.some((p) => line.includes(p)))
      : lines;
    finish(matched.join("\n"));
  }
  if (args[0] === "choose") {
    const chosen = (state.gumChoose ?? []).shift();
    if (!chosen) finish(undefined, 130);
    finish(Array.isArray(chosen) ? chosen.join("\n") : String(chosen));
  }
  finish(undefined, 1, "Unexpected gum args: " + args.join(" "));
}

finish(undefined, 1, "Unexpected command: " + cmd);
`;

interface MockHermesOptions {
  username?: string;
  password?: string;
  useLegacyWsTicket?: boolean;
  existingVaultItems?: Array<Record<string, unknown>>;
  failLabel?: string;
  echoSecretInError?: boolean;
}

interface MockHermesRecord {
  server: ReturnType<typeof Bun.serve>;
  url: string;
  requests: Array<{
    method: string;
    path: string;
    origin: string | null;
    cookie: string | null;
    body?: unknown;
  }>;
  wsUpgrades: Array<{
    origin: string | null;
    protocols: string | null;
  }>;
  rpcCalls: Array<{
    method: string;
    params: Record<string, unknown>;
  }>;
  vaultItems: Array<Record<string, unknown>>;
}

function startMockHermes(opts: MockHermesOptions = {}): MockHermesRecord {
  const expectedUser = opts.username ?? "lotus";
  const expectedPass = opts.password ?? "hermes-super-secret";
  const validTickets = new Set<string>();
  const requests: MockHermesRecord["requests"] = [];
  const wsUpgrades: MockHermesRecord["wsUpgrades"] = [];
  const rpcCalls: MockHermesRecord["rpcCalls"] = [];
  const vaultItems: Array<Record<string, unknown>> = (opts.existingVaultItems ?? []).map(
    (item) => ({ ...item }),
  );
  let seq = 1;

  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(req, srv) {
      const parsed = new URL(req.url);
      const origin = req.headers.get("origin");
      const cookie = req.headers.get("cookie");

      if (parsed.pathname === "/api/ws") {
        const protocols = req.headers.get("sec-websocket-protocol");
        wsUpgrades.push({ origin, protocols });
        const parts = (protocols ?? "").split(",").map((p) => p.trim());
        const ticketProto = parts.find((p) => p.startsWith("hermes-gateway-ticket."));
        const ticket = ticketProto?.slice("hermes-gateway-ticket.".length) ?? "";
        if (!parts.includes("hermes-gateway-v1") || !validTickets.has(ticket)) {
          return new Response("Unauthorized", { status: 401 });
        }
        validTickets.delete(ticket);
        if (origin !== parsed.origin) {
          return new Response("Origin mismatch", { status: 403 });
        }
        const upgraded = srv.upgrade(req, {
          headers: { "Sec-WebSocket-Protocol": "hermes-gateway-v1" },
        });
        if (upgraded) return;
        return new Response("Upgrade failed", { status: 400 });
      }

      if (parsed.pathname === "/api/auth/providers" && req.method === "GET") {
        requests.push({ method: req.method, path: parsed.pathname, origin, cookie });
        return Response.json({
          providers: [
            { name: "basic", display_name: "Username & Password", supports_password: true },
          ],
        });
      }

      if (parsed.pathname === "/auth/password-login" && req.method === "POST") {
        const body = (await req.json()) as {
          provider?: string;
          username?: string;
          password?: string;
        };
        requests.push({ method: req.method, path: parsed.pathname, origin, cookie, body });
        if (body.provider !== "basic" || body.username !== expectedUser || body.password !== expectedPass) {
          return Response.json(
            { detail: opts.echoSecretInError ? `Invalid credentials (${body.password})` : "Invalid credentials" },
            { status: 401 },
          );
        }
        const headers = new Headers({ "Content-Type": "application/json" });
        headers.append("Set-Cookie", "hermes_at=access-token-123; Path=/; HttpOnly; SameSite=Lax");
        headers.append("Set-Cookie", "hermes_webapp_signin_test=binding-abc; Path=/; HttpOnly; SameSite=Lax");
        return new Response(JSON.stringify({ ok: true, next: "/" }), { status: 200, headers });
      }

      if (
        (parsed.pathname === "/api/webapp/socket-ticket" || parsed.pathname === "/api/auth/ws-ticket") &&
        req.method === "POST"
      ) {
        requests.push({
          method: req.method,
          path: parsed.pathname + parsed.search,
          origin,
          cookie,
        });
        if (parsed.pathname === "/api/webapp/socket-ticket" && opts.useLegacyWsTicket) {
          return Response.json({ detail: "Not Found" }, { status: 404 });
        }
        if (origin !== parsed.origin) {
          return Response.json({ detail: "Cross-origin cookie write refused" }, { status: 403 });
        }
        if (!cookie?.includes("hermes_at=access-token-123") || !cookie.includes("hermes_webapp_signin_test=binding-abc")) {
          return Response.json({ detail: "Unauthorized" }, { status: 401 });
        }
        const ticket = `ticket-${seq++}`;
        validTickets.add(ticket);
        return Response.json({ ticket, ttl_seconds: 30 });
      }

      if (parsed.pathname === "/auth/logout" && req.method === "POST") {
        requests.push({ method: req.method, path: parsed.pathname, origin, cookie });
        return new Response(null, { status: 302, headers: { Location: "/login" } });
      }

      return Response.json({ detail: "Not Found" }, { status: 404 });
    },
    websocket: {
      open(ws) {
        // Hermes sends an unsolicited gateway.ready event upon WS accept.
        ws.send(JSON.stringify({ jsonrpc: "2.0", method: "event", params: { type: "gateway.ready" } }));
      },
      message(ws, raw) {
        const frame = JSON.parse(typeof raw === "string" ? raw : Buffer.from(raw).toString("utf8")) as {
          id: number;
          method: string;
          params: Record<string, unknown>;
        };
        rpcCalls.push({ method: frame.method, params: frame.params });

        if (frame.method === "vault.list") {
          ws.send(JSON.stringify({ jsonrpc: "2.0", id: frame.id, result: { items: vaultItems } }));
          return;
        }

        if (frame.method === "vault.add") {
          if (opts.failLabel && frame.params.label === opts.failLabel) {
            const secret = (frame.params.secret ?? {}) as Record<string, string>;
            const msg = opts.echoSecretInError
              ? `rejected password=${secret.password}`
              : "vault validation failed";
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: frame.id, error: { code: 5095, message: msg } }));
            return;
          }
          const id = `vault_new_${seq++}`;
          const secret = (frame.params.secret ?? {}) as Record<string, unknown>;
          vaultItems.push({
            id,
            kind: frame.params.kind,
            label: frame.params.label,
            origin: frame.params.origin,
            backend: "local",
            identifier: secret.identifier ?? null,
            identifier_type: secret.identifier_type ?? null,
            revision: 0,
            _secret: secret,
          });
          ws.send(JSON.stringify({ jsonrpc: "2.0", id: frame.id, result: { id } }));
          return;
        }

        if (frame.method === "vault.update") {
          const target = vaultItems.find((item) => item.id === frame.params.id);
          if (!target) {
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: frame.id, error: { code: 5095, message: "not found" } }));
            return;
          }
          if (
            frame.params.expected_revision !== undefined &&
            target.revision !== frame.params.expected_revision
          ) {
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: frame.id, error: { code: 5195, message: "revision conflict" } }));
            return;
          }
          target.label = frame.params.label;
          target.origin = frame.params.origin;
          target.revision = Number(target.revision ?? 0) + 1;
          target._secret = frame.params.secret;
          ws.send(JSON.stringify({ jsonrpc: "2.0", id: frame.id, result: { id: target.id } }));
          return;
        }

        ws.send(JSON.stringify({ jsonrpc: "2.0", id: frame.id, error: { code: -32601, message: "Method not found" } }));
      },
    },
  });

  return {
    server,
    url: `http://127.0.0.1:${server.port}`,
    requests,
    wsUpgrades,
    rpcCalls,
    vaultItems,
  };
}

const tempDirs: string[] = [];
const servers: Array<ReturnType<typeof Bun.serve>> = [];

afterEach(async () => {
  for (const s of servers.splice(0)) {
    s.stop(true);
  }
  for (const dir of tempDirs.splice(0)) {
    await rm(dir, { recursive: true, force: true });
  }
});

async function runScript(
  cliState: Record<string, unknown>,
  args: string[] = [],
  extraEnv: Record<string, string | undefined> = {},
) {
  const dir = await mkdtemp(join(tmpdir(), "send-hermes-test-"));
  tempDirs.push(dir);

  const binDir = join(dir, "bin");
  await Bun.$`mkdir -p ${binDir}`.quiet();
  for (const name of ["bw", "gum"]) {
    const file = join(binDir, name);
    await writeFile(file, FAKE_CLI, "utf8");
    await chmod(file, 0o755);
  }

  const statePath = join(dir, "state.json");
  await writeFile(statePath, JSON.stringify({ calls: [], ...cliState }), "utf8");

  const proc = Bun.spawn([process.execPath, SCRIPT_PATH, ...args], {
    env: {
      ...process.env,
      PATH: `${binDir}:${process.env.PATH ?? ""}`,
      TEST_CLI_STATE: statePath,
      SEND_HERMES_CREDENTIALS_ALLOW_NON_TTY: "1",
      BW_SESSION: undefined,
      HERMES_URL: undefined,
      ...extraEnv,
    },
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });

  const [stdout, stderr, exitCode] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  const finalState = JSON.parse(await readFile(statePath, "utf8"));

  return { exitCode, stdout, stderr, cliState: finalState };
}

test("adds new login with TOTP and updates matching existing local login", async () => {
  const hermes = startMockHermes({
    existingVaultItems: [
      {
        id: "vault_existing_1",
        kind: "login",
        label: "Old GitHub",
        origin: "https://github.com",
        backend: "local",
        identifier: "fryuni@example.com",
        identifier_type: "email",
        revision: 3,
      },
    ],
  });
  servers.push(hermes.server);

  const result = await runScript(
    {
      bwStatus: "unlocked",
      gumFilterSelect: ["GitHub", "GitLab"],
      items: [
        {
          id: "hermes-1",
          type: 1,
          name: "Hermes Dashboard",
          login: {
            username: "lotus",
            password: "hermes-super-secret",
            uris: [{ uri: `${hermes.url}/login` }],
          },
        },
        {
          id: "gh-1",
          type: 1,
          name: "GitHub",
          login: {
            username: "FRYUNI@example.com",
            password: "gh-new-password-999",
            uris: [{ uri: "https://github.com:443/session" }],
          },
        },
        {
          id: "gl-1",
          type: 1,
          name: "GitLab",
          login: {
            username: "fryuni",
            password: "gl-secret-password-777",
            totp: "JBSWY3DPEHPK3PXP",
            uris: [{ uri: "gitlab.com/users/sign_in" }],
          },
        },
        {
          id: "note-1",
          type: 2,
          name: "Plain Secure Note",
        },
      ],
    },
    ["--hermes-url", hermes.url],
    { BW_SESSION: "existing-session" },
  );

  expect(result.exitCode).toBe(0);
  expect(result.stdout).toContain("Updated [login] GitHub (https://github.com) -> vault_existing_1");
  expect(result.stdout).toContain("Added [login] GitLab (https://gitlab.com) -> vault_new_");
  expect(result.stdout).toContain("2 credential(s) synced");

  // Ensure secrets never appear in stdout/stderr.
  const combinedOutput = result.stdout + result.stderr;
  expect(combinedOutput).not.toContain("hermes-super-secret");
  expect(combinedOutput).not.toContain("gh-new-password-999");
  expect(combinedOutput).not.toContain("gl-secret-password-777");
  expect(combinedOutput).not.toContain("JBSWY3DPEHPK3PXP");

  // Hermes's own login must be excluded from the interactive credential picker.
  const filterCall = result.cliState.calls.find(
    (c: { cmd: string; args: string[] }) => c.cmd === "gum" && c.args[0] === "filter",
  );
  expect(filterCall.stdinLines.some((line: string) => line.includes("Hermes Dashboard"))).toBe(false);
  expect(filterCall.stdinLines.some((line: string) => line.includes("Plain Secure Note"))).toBe(false);

  // Verify Hermes auth, WS ticket, WS upgrade headers, RPC calls, and logout.
  expect(hermes.requests.map((r) => r.path)).toEqual([
    "/api/auth/providers",
    "/auth/password-login",
    "/api/webapp/socket-ticket?socket=gateway",
    "/auth/logout",
  ]);
  expect(hermes.wsUpgrades).toHaveLength(1);
  expect(hermes.wsUpgrades[0].origin).toBe(hermes.url);
  expect(hermes.wsUpgrades[0].protocols).toMatch(/^hermes-gateway-v1, hermes-gateway-ticket\.ticket-/);

  const updateCall = hermes.rpcCalls.find((c) => c.method === "vault.update");
  expect(updateCall?.params).toEqual({
    id: "vault_existing_1",
    expected_revision: 3,
    label: "GitHub",
    origin: "https://github.com",
    secret: {
      identifier_type: "email",
      identifier: "FRYUNI@example.com",
      password: "gh-new-password-999",
      otp_secret: "",
    },
  });

  const addCall = hermes.rpcCalls.find((c) => c.method === "vault.add");
  expect(addCall?.params).toEqual({
    kind: "login",
    label: "GitLab",
    origin: "https://gitlab.com",
    secret: {
      identifier_type: "username",
      identifier: "fryuni",
      password: "gl-secret-password-777",
      otp_secret: "JBSWY3DPEHPK3PXP",
    },
  });
});

test("unlocks locked Bitwarden vault via --passwordenv without leaking password in argv", async () => {
  const hermes = startMockHermes();
  servers.push(hermes.server);

  const result = await runScript(
    {
      bwStatus: "locked",
      masterPassword: "my-bw-master-password",
      gumInputs: ["my-bw-master-password"],
      gumFilterSelect: ["Example"],
      items: [
        {
          id: "h-1",
          type: 1,
          name: "Hermes",
          login: { username: "lotus", password: "hermes-super-secret", uris: [{ uri: hermes.url }] },
        },
        {
          id: "ex-1",
          type: 1,
          name: "Example",
          login: {
            username: "+55 11 99999-1234",
            password: "example-password",
            uris: [{ uri: "https://example.com" }],
          },
        },
      ],
    },
    ["--hermes-url", hermes.url],
  );

  expect(result.exitCode).toBe(0);
  const unlockCall = result.cliState.calls.find(
    (c: { cmd: string; args: string[] }) => c.cmd === "bw" && c.args[0] === "unlock",
  );
  expect(unlockCall.hasUnlockEnv).toBe(true);
  expect(unlockCall.args.join(" ")).not.toContain("my-bw-master-password");

  const listCall = result.cliState.calls.find(
    (c: { cmd: string; args: string[] }) => c.cmd === "bw" && c.args[0] === "list",
  );
  expect(listCall.bwSession).toBe("minted-bw-session-token");

  const addCall = hermes.rpcCalls.find((c) => c.method === "vault.add");
  expect((addCall?.params.secret as Record<string, string>).identifier_type).toBe("phone");
});

test("supports missing-URI login, multi-origin login, card, address, and legacy ws-ticket fallback", async () => {
  const hermes = startMockHermes({ useLegacyWsTicket: true });
  servers.push(hermes.server);

  const result = await runScript(
    {
      bwStatus: "unlocked",
      gumFilterSelect: ["No-URI Login", "Multi-Origin", "Visa Card", "Home"],
      gumChoose: [["https://alpha.example", "https://beta.example"]],
      // Ordered prompts match alphabetical candidate order: Home (address), No-URI Login, Visa Card
      gumInputs: ["shop.example.com", "corp.example.com", "https://pay.example.com/checkout"],
      items: [
        {
          id: "h-1",
          type: 1,
          name: "Hermes",
          login: { username: "lotus", password: "hermes-super-secret", uris: [{ uri: hermes.url }] },
        },
        {
          id: "no-uri",
          type: 1,
          name: "No-URI Login",
          login: { username: "alice", password: "alice-password", uris: [] },
        },
        {
          id: "multi-uri",
          type: 1,
          name: "Multi-Origin",
          login: {
            username: "bob",
            password: "bob-password",
            uris: [
              { uri: "https://alpha.example/login" },
              { uri: "https://never.example", match: 5 },
              { uri: "https://beta.example/auth" },
            ],
          },
        },
        {
          id: "card-1",
          type: 3,
          name: "Visa Card",
          card: {
            cardholderName: "Luiz Ferraz",
            number: "4111 1111 1111 4242",
            expMonth: "12",
            expYear: "2029",
            code: "123",
          },
        },
        {
          id: "addr-1",
          type: 4,
          name: "Home",
          identity: {
            address1: "123 Main St",
            address2: "Apt 4",
            city: "Sao Paulo",
            state: "SP",
            postalCode: "01000-000",
            country: "Brazil",
          },
        },
      ],
    },
    ["--hermes-url", hermes.url, "--no-sync"],
    { BW_SESSION: "existing-session" },
  );

  expect(result.exitCode).toBe(0);
  // --no-sync skipped bw sync.
  expect(
    result.cliState.calls.some(
      (c: { cmd: string; args: string[] }) => c.cmd === "bw" && c.args[0] === "sync",
    ),
  ).toBe(false);

  // Fallback to /api/auth/ws-ticket happened after 404 on /api/webapp/socket-ticket.
  expect(hermes.requests.map((r) => r.path)).toContain("/api/webapp/socket-ticket?socket=gateway");
  expect(hermes.requests.map((r) => r.path)).toContain("/api/auth/ws-ticket");

  const adds = hermes.rpcCalls.filter((c) => c.method === "vault.add").map((c) => c.params);
  expect(adds).toHaveLength(5);

  expect(adds).toContainEqual({
    kind: "address",
    label: "Home",
    origin: "https://shop.example.com",
    secret: {
      address_line1: "123 Main St",
      address_line2: "Apt 4",
      city: "Sao Paulo",
      state: "SP",
      postal_code: "01000-000",
      country: "Brazil",
    },
  });
  expect(adds).toContainEqual({
    kind: "login",
    label: "Multi-Origin",
    origin: "https://alpha.example",
    secret: { identifier_type: "username", identifier: "bob", password: "bob-password" },
  });
  expect(adds).toContainEqual({
    kind: "login",
    label: "Multi-Origin",
    origin: "https://beta.example",
    secret: { identifier_type: "username", identifier: "bob", password: "bob-password" },
  });
  expect(adds).toContainEqual({
    kind: "login",
    label: "No-URI Login",
    origin: "https://corp.example.com",
    secret: { identifier_type: "username", identifier: "alice", password: "alice-password" },
  });
  expect(adds).toContainEqual({
    kind: "payment",
    label: "Visa Card",
    origin: "https://pay.example.com",
    secret: {
      card_number: "4111111111114242",
      cardholder_name: "Luiz Ferraz",
      exp_month: "12",
      exp_year: "2029",
      cvc: "123",
    },
  });
});

test("scrubs secrets from errors and continues on partial item failure", async () => {
  const hermes = startMockHermes({ failLabel: "Broken Site", echoSecretInError: true });
  servers.push(hermes.server);

  const result = await runScript(
    {
      bwStatus: "unlocked",
      gumFilterSelect: ["Broken Site", "Good Site"],
      items: [
        {
          id: "h-1",
          type: 1,
          name: "Hermes",
          login: { username: "lotus", password: "hermes-super-secret", uris: [{ uri: hermes.url }] },
        },
        {
          id: "b-1",
          type: 1,
          name: "Broken Site",
          login: {
            username: "u1",
            password: "must-not-leak-password",
            uris: [{ uri: "https://broken.example" }],
          },
        },
        {
          id: "g-1",
          type: 1,
          name: "Good Site",
          login: {
            username: "u2",
            password: "good-password",
            uris: [{ uri: "https://good.example" }],
          },
        },
      ],
    },
    ["--hermes-url", hermes.url],
    { BW_SESSION: "existing-session" },
  );

  expect(result.exitCode).toBe(1);
  expect(result.stderr).toContain("Failed [login] Broken Site");
  expect(result.stderr).toContain("[REDACTED]");
  expect(result.stderr).not.toContain("must-not-leak-password");
  expect(result.stdout).toContain("Added [login] Good Site (https://good.example)");
});

test("dry-run previews items without contacting Hermes", async () => {
  const hermes = startMockHermes();
  servers.push(hermes.server);

  const result = await runScript(
    {
      bwStatus: "unlocked",
      gumFilterSelect: ["Example"],
      items: [
        {
          id: "ex-1",
          type: 1,
          name: "Example",
          login: {
            username: "me@example.com",
            password: "never-printed-password",
            totp: "otpauth://totp/Example:me?secret=JBSWY3DPEHPK3PXP",
            uris: [{ uri: "https://example.com" }],
          },
        },
      ],
    },
    ["--hermes-url", hermes.url, "--dry-run"],
    { BW_SESSION: "existing-session" },
  );

  expect(result.exitCode).toBe(0);
  expect(result.stdout).toContain("Dry run");
  expect(result.stdout).toContain("[login] Example (me@example.com) -> https://example.com [2FA]");
  expect(result.stdout).not.toContain("never-printed-password");
  expect(hermes.requests).toHaveLength(0);
});

test("exits cleanly on unauthenticated Bitwarden or cancelled selection", async () => {
  const unauth = await runScript({ bwStatus: "unauthenticated", items: [] });
  expect(unauth.exitCode).toBe(1);
  expect(unauth.stderr).toContain("bw login");

  const hermes = startMockHermes();
  servers.push(hermes.server);
  const cancelled = await runScript(
    {
      bwStatus: "unlocked",
      gumCancel: true,
      items: [
        {
          id: "h-1",
          type: 1,
          name: "Hermes",
          login: { username: "lotus", password: "hermes-super-secret", uris: [{ uri: hermes.url }] },
        },
        {
          id: "ex-1",
          type: 1,
          name: "Example",
          login: { username: "u", password: "p", uris: [{ uri: "https://example.com" }] },
        },
      ],
    },
    ["--hermes-url", hermes.url],
    { BW_SESSION: "existing-session" },
  );
  expect(cancelled.exitCode).toBe(0);
  expect(cancelled.stdout).toContain("No credentials selected.");
  expect(hermes.requests).toHaveLength(0);
});
