#!/usr/bin/env bun

// Interactive helper for the notebook: pick one or more credentials from
// Bitwarden CLI (`bw`) using `gum`, authenticate to the Hermes Webapp using
// the Hermes credential stored in Bitwarden, and add/update the selected
// credentials in Hermes's encrypted local vault over its gateway JSON-RPC WS.

const DEFAULT_HERMES_URL = "https://hermes.loem.lferraz.dev";
const GATEWAY_WS_PROTOCOL = "hermes-gateway-v1";
const GATEWAY_TICKET_PREFIX = "hermes-gateway-ticket.";
const DEFAULT_CONNECT_TIMEOUT_MS = 15_000;
const DEFAULT_RPC_TIMEOUT_MS = 30_000;

interface CliOptions {
  hermesUrl: string;
  hermesItem?: string;
  sync: boolean;
  dryRun: boolean;
  help: boolean;
}

interface BitwardenStatus {
  status?: string;
  userEmail?: string | null;
}

interface BitwardenUri {
  uri?: string | null;
  match?: number | null;
}

interface BitwardenLogin {
  username?: string | null;
  password?: string | null;
  totp?: string | null;
  uris?: BitwardenUri[] | null;
}

interface BitwardenCard {
  cardholderName?: string | null;
  number?: string | null;
  expMonth?: string | null;
  expYear?: string | null;
  code?: string | null;
}

interface BitwardenIdentity {
  address1?: string | null;
  address2?: string | null;
  city?: string | null;
  state?: string | null;
  postalCode?: string | null;
  country?: string | null;
}

interface BitwardenItem {
  id: string;
  type: number;
  name?: string | null;
  deletedDate?: string | null;
  login?: BitwardenLogin | null;
  card?: BitwardenCard | null;
  identity?: BitwardenIdentity | null;
}

type VaultKind = "login" | "payment" | "address";
type IdentifierType = "email" | "phone" | "username";

interface Candidate {
  bwId: string;
  kind: VaultKind;
  label: string;
  origins: string[];
  displayBase: string;
  identifierType?: IdentifierType;
  identifier?: string;
  password?: string;
  otpSecret?: string;
  otpWarning?: string;
  paymentSecret?: Record<string, string>;
  addressSecret?: Record<string, string>;
}

interface ResolvedVaultEntry {
  kind: VaultKind;
  label: string;
  origin: string;
  identifierType?: IdentifierType;
  identifier?: string;
  hasOtp: boolean;
  secret: Record<string, string>;
  warning?: string;
}

interface HermesVaultItemMeta {
  id: string;
  kind: string;
  label: string;
  origin?: string | null;
  backend?: string;
  identifier?: string | null;
  identifier_type?: string | null;
  revision?: number;
}

function usage(): string {
  return [
    "Usage: send-hermes-credentials [options]",
    "",
    "Select credentials from Bitwarden and add/update them in the Hermes vault.",
    "",
    "Options:",
    `  --hermes-url <url>      Hermes Webapp URL (default: ${DEFAULT_HERMES_URL} or $HERMES_URL)`,
    "  --hermes-item <id|name> Bitwarden item ID or exact name for Hermes sign-in",
    "  --no-sync               Skip `bw sync` before listing credentials",
    "  --dry-run               Show what would be sent without contacting Hermes",
    "  -h, --help              Show this help message",
  ].join("\n");
}

function parseArgs(argv: string[]): CliOptions {
  const opts: CliOptions = {
    hermesUrl: process.env.HERMES_URL?.trim() || DEFAULT_HERMES_URL,
    sync: true,
    dryRun: false,
    help: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "-h" || arg === "--help") {
      opts.help = true;
    } else if (arg === "--no-sync") {
      opts.sync = false;
    } else if (arg === "--dry-run") {
      opts.dryRun = true;
    } else if (arg === "--hermes-url") {
      const value = argv[++i];
      if (!value) throw new Error("--hermes-url requires a value");
      opts.hermesUrl = value;
    } else if (arg.startsWith("--hermes-url=")) {
      const value = arg.slice("--hermes-url=".length);
      if (!value) throw new Error("--hermes-url requires a value");
      opts.hermesUrl = value;
    } else if (arg === "--hermes-item") {
      const value = argv[++i];
      if (!value) throw new Error("--hermes-item requires a value");
      opts.hermesItem = value;
    } else if (arg.startsWith("--hermes-item=")) {
      const value = arg.slice("--hermes-item=".length);
      if (!value) throw new Error("--hermes-item requires a value");
      opts.hermesItem = value;
    } else {
      throw new Error(`Unknown argument: ${arg}\n\n${usage()}`);
    }
  }

  return opts;
}

function sanitizeInline(value: string): string {
  return value.replace(/[\r\n\t]+/g, " ").replace(/\s+/g, " ").trim();
}

function normalizeOrigin(raw: string): string | null {
  let value = raw.trim();
  if (!value) return null;
  if (!value.includes("://")) {
    // Bitwarden users frequently save bare domains like `github.com` or `example.com/login`.
    if (/^[A-Za-z0-9.-]+(:\d+)?(\/.*)?$/.test(value)) {
      value = `https://${value}`;
    } else {
      return null;
    }
  }
  try {
    const parsed = new URL(value);
    if (!parsed.protocol || !parsed.hostname) return null;
    const scheme = parsed.protocol.toLowerCase().replace(/:$/, "");
    const host = parsed.hostname.toLowerCase();
    const port = parsed.port;
    const isDefaultPort =
      !port ||
      (scheme === "http" && port === "80") ||
      (scheme === "https" && port === "443");
    const serializedHost =
      host.includes(":") && !host.startsWith("[") ? `[${host}]` : host;
    return isDefaultPort
      ? `${scheme}://${serializedHost}`
      : `${scheme}://${serializedHost}:${port}`;
  } catch {
    return null;
  }
}

function inferIdentifierType(identifier: string): IdentifierType {
  const trimmed = identifier.trim();
  if (/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(trimmed)) {
    return "email";
  }
  const digits = trimmed.replace(/\D/g, "");
  if (
    digits.length >= 7 &&
    /^\+?[\d\s().-]+$/.test(trimmed) &&
    !/[A-Za-z]/.test(trimmed)
  ) {
    return "phone";
  }
  return "username";
}

function validateHermesOtp(raw: string): { value?: string; warning?: string } {
  const trimmed = raw.trim();
  if (!trimmed) return {};

  const allowedAlgos = new Set(["SHA1", "SHA256", "SHA512"]);
  let seed = trimmed;
  let digits = 6;
  let period = 30;
  let algo = "SHA1";

  if (trimmed.toLowerCase().startsWith("otpauth://")) {
    let parsed: URL;
    try {
      parsed = new URL(trimmed);
    } catch {
      return { warning: "skipped invalid otpauth:// TOTP value" };
    }
    if (parsed.hostname.toLowerCase() !== "totp") {
      return { warning: "skipped unsupported non-TOTP authenticator URI" };
    }
    seed = parsed.searchParams.get("secret") ?? "";
    const rawDigits = parsed.searchParams.get("digits");
    const rawPeriod = parsed.searchParams.get("period");
    const rawAlgo = parsed.searchParams.get("algorithm");
    if (rawDigits !== null) digits = Number(rawDigits);
    if (rawPeriod !== null) period = Number(rawPeriod);
    if (rawAlgo !== null) algo = rawAlgo.toUpperCase().replace(/-/g, "");
    if (
      !Number.isInteger(digits) ||
      digits < 6 ||
      digits > 8 ||
      !Number.isInteger(period) ||
      period <= 0 ||
      !allowedAlgos.has(algo)
    ) {
      return { warning: "skipped TOTP with unsupported parameters" };
    }
  } else if (trimmed.includes("://")) {
    return { warning: "skipped unsupported authenticator URI format" };
  }

  const cleanedSeed = seed.replace(/[\s-]/g, "").toUpperCase().replace(/=+$/, "");
  if (!cleanedSeed || /[^A-Z2-7]/.test(cleanedSeed)) {
    return { warning: "skipped non-base32 TOTP secret" };
  }

  return { value: trimmed };
}

function extractItemOrigins(uris: BitwardenUri[] | null | undefined): string[] {
  const httpOrigins: string[] = [];
  const otherOrigins: string[] = [];

  for (const entry of uris ?? []) {
    // Bitwarden URI match === 5 means "Never".
    if (entry?.match === 5) continue;
    const raw = entry?.uri?.trim();
    if (!raw) continue;
    const normalized = normalizeOrigin(raw);
    if (!normalized) continue;
    if (normalized.startsWith("https://") || normalized.startsWith("http://")) {
      if (!httpOrigins.includes(normalized)) httpOrigins.push(normalized);
    } else if (!otherOrigins.includes(normalized)) {
      otherOrigins.push(normalized);
    }
  }

  return httpOrigins.length > 0 ? httpOrigins : otherOrigins;
}

function scrubSecrets(text: string, secrets: Iterable<string>): string {
  let scrubbed = text;
  for (const secret of secrets) {
    if (secret && secret.length >= 3 && scrubbed.includes(secret)) {
      scrubbed = scrubbed.split(secret).join("[REDACTED]");
    }
  }
  return scrubbed;
}

async function runCommand(
  cmd: string[],
  options: {
    env?: Record<string, string | undefined>;
    stdinText?: string;
    inheritStdin?: boolean;
    inheritStderr?: boolean;
  } = {},
): Promise<{ exitCode: number; stdout: string; stderr: string }> {
  let proc: ReturnType<typeof Bun.spawn>;
  try {
    proc = Bun.spawn(cmd, {
      env: options.env ?? process.env,
      stdin:
        options.stdinText !== undefined
          ? new TextEncoder().encode(options.stdinText)
          : options.inheritStdin
            ? "inherit"
            : "ignore",
      stdout: "pipe",
      stderr: options.inheritStderr ? "inherit" : "pipe",
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw new Error(`Failed to execute ${cmd[0]}: ${message}`);
  }

  const [stdout, stderr, exitCode] = await Promise.all([
    new Response(proc.stdout).text(),
    options.inheritStderr ? Promise.resolve("") : new Response(proc.stderr).text(),
    proc.exited,
  ]);

  return { exitCode, stdout, stderr };
}

function isInteractiveTty(): boolean {
  return Boolean(
    process.stdin.isTTY || process.env.SEND_HERMES_CREDENTIALS_ALLOW_NON_TTY === "1",
  );
}

async function runGum(
  args: string[],
  stdinText?: string,
): Promise<{ exitCode: number; stdout: string }> {
  // Always inherit stderr so gum can render its interactive TUI on the terminal
  // even when options are piped over stdin.
  const result = await runCommand(["gum", ...args], {
    stdinText,
    inheritStdin: stdinText === undefined,
    inheritStderr: true,
  });
  return { exitCode: result.exitCode, stdout: result.stdout };
}

async function promptPassword(header: string, placeholder: string): Promise<string> {
  if (!isInteractiveTty()) {
    throw new Error(
      "Bitwarden vault is locked and stdin is not interactive. Unlock it first with `export BW_SESSION=\"$(bw unlock --raw)\"`.",
    );
  }
  const result = await runGum([
    "input",
    "--password",
    `--header=${header}`,
    `--placeholder=${placeholder}`,
  ]);
  if (result.exitCode !== 0) {
    throw new Error("Bitwarden unlock cancelled.");
  }
  const password = result.stdout.replace(/\r?\n$/, "");
  if (!password) {
    throw new Error("Master password is required to unlock Bitwarden.");
  }
  return password;
}

async function promptText(header: string, placeholder: string): Promise<string | null> {
  if (!isInteractiveTty()) {
    return null;
  }
  const result = await runGum([
    "input",
    `--header=${header}`,
    `--placeholder=${placeholder}`,
  ]);
  if (result.exitCode !== 0) {
    return null;
  }
  return result.stdout.trim();
}

async function runBw(
  args: string[],
  bwSession?: string,
  extraEnv?: Record<string, string>,
): Promise<{ exitCode: number; stdout: string; stderr: string }> {
  const env: Record<string, string | undefined> = {
    ...process.env,
    NO_COLOR: "1",
    ...(bwSession ? { BW_SESSION: bwSession } : {}),
    ...(extraEnv ?? {}),
  };
  return runCommand(["bw", ...args, "--nointeraction"], { env });
}

async function ensureBitwardenSession(): Promise<string | undefined> {
  const statusRes = await runBw(["status"], process.env.BW_SESSION);
  if (statusRes.exitCode !== 0) {
    throw new Error(
      `Bitwarden CLI (\`bw status\`) failed: ${statusRes.stderr.trim() || statusRes.stdout.trim() || `exit ${statusRes.exitCode}`}`,
    );
  }

  let status: BitwardenStatus;
  try {
    status = JSON.parse(statusRes.stdout);
  } catch {
    throw new Error("Could not parse JSON output from `bw status`.");
  }

  if (status.status === "unauthenticated") {
    throw new Error("Bitwarden CLI is not logged in. Run `bw login` first.");
  }

  if (status.status === "unlocked") {
    return process.env.BW_SESSION;
  }

  if (status.status !== "locked") {
    throw new Error(`Unexpected Bitwarden status: ${String(status.status)}`);
  }

  const masterPassword = await promptPassword(
    "Unlock Bitwarden vault",
    "Bitwarden master password",
  );
  const unlockRes = await runBw(
    ["unlock", "--raw", "--passwordenv", "HERMES_BW_UNLOCK_PASSWORD"],
    undefined,
    { HERMES_BW_UNLOCK_PASSWORD: masterPassword },
  );
  if (unlockRes.exitCode !== 0 || !unlockRes.stdout.trim()) {
    const reason = scrubSecrets(
      unlockRes.stderr.trim() || unlockRes.stdout.trim() || "unlock failed",
      [masterPassword],
    );
    throw new Error(`Bitwarden unlock failed: ${reason}`);
  }

  return unlockRes.stdout.trim();
}

async function fetchBitwardenItems(
  bwSession: string | undefined,
  sync: boolean,
): Promise<BitwardenItem[]> {
  if (sync) {
    const syncRes = await runBw(["sync"], bwSession);
    if (syncRes.exitCode !== 0) {
      const detail = syncRes.stderr.trim() || syncRes.stdout.trim();
      console.error(
        `Warning: \`bw sync\` failed${detail ? ` (${detail})` : ""}; continuing with cached Bitwarden data.`,
      );
    }
  }

  const listRes = await runBw(["list", "items"], bwSession);
  if (listRes.exitCode !== 0) {
    throw new Error(
      `Failed to list Bitwarden items: ${listRes.stderr.trim() || listRes.stdout.trim() || `exit ${listRes.exitCode}`}`,
    );
  }

  let items: unknown;
  try {
    items = JSON.parse(listRes.stdout || "[]");
  } catch {
    throw new Error("Could not parse JSON output from `bw list items`.");
  }
  if (!Array.isArray(items)) {
    throw new Error("Unexpected response shape from `bw list items`.");
  }

  return (items as BitwardenItem[]).filter((item) => !item.deletedDate);
}

async function findHermesCredential(
  items: BitwardenItem[],
  hermesUrl: URL,
  explicitSelector?: string,
): Promise<{ id: string; name: string; username: string; password: string }> {
  const loginItems = items.filter(
    (item) =>
      item.type === 1 &&
      Boolean(item.login?.username?.trim()) &&
      Boolean(item.login?.password),
  );

  let matches: BitwardenItem[];
  if (explicitSelector) {
    const needle = explicitSelector.trim().toLowerCase();
    matches = loginItems.filter(
      (item) =>
        item.id.toLowerCase() === needle ||
        (item.name ?? "").trim().toLowerCase() === needle,
    );
  } else {
    const targetOrigin = normalizeOrigin(hermesUrl.href);
    const targetHost = hermesUrl.hostname.toLowerCase();

    matches = loginItems.filter((item) =>
      extractItemOrigins(item.login?.uris).includes(targetOrigin ?? ""),
    );

    if (matches.length === 0) {
      matches = loginItems.filter((item) =>
        extractItemOrigins(item.login?.uris).some((origin) => {
          try {
            return new URL(origin).hostname.toLowerCase() === targetHost;
          } catch {
            return false;
          }
        }),
      );
    }
  }

  if (matches.length === 0) {
    const targetDesc = explicitSelector
      ? `matching "${explicitSelector}"`
      : `with URI matching ${hermesUrl.origin}`;
    throw new Error(
      `No Bitwarden login with username and password found ${targetDesc} for Hermes authentication. Add it in Bitwarden or pass --hermes-item <name|id>.`,
    );
  }

  let chosen = matches[0];
  if (matches.length > 1) {
    if (!isInteractiveTty()) {
      throw new Error(
        `Multiple Bitwarden items match ${hermesUrl.origin}. Pass --hermes-item <id|name> to disambiguate.`,
      );
    }
    const labels = buildUniqueDisplayMap(
      matches.map((item) => ({
        item,
        base: `${sanitizeInline(item.name || hermesUrl.hostname)} — ${sanitizeInline(item.login?.username || "")}`,
        id: item.id,
      })),
    );
    const pick = await runGum(
      [
        "filter",
        "--limit=1",
        `--header=Multiple Bitwarden items match ${hermesUrl.origin} — select Hermes login:`,
        "--placeholder=Filter Hermes login...",
      ],
      `${Array.from(labels.keys()).join("\n")}\n`,
    );
    const selectedLine = pick.stdout.trim();
    const resolved = labels.get(selectedLine);
    if (pick.exitCode !== 0 || !resolved) {
      throw new Error("Hermes credential selection cancelled.");
    }
    chosen = resolved;
  }

  return {
    id: chosen.id,
    name: sanitizeInline(chosen.name || hermesUrl.origin),
    username: chosen.login!.username!.trim(),
    password: chosen.login!.password!,
  };
}

function buildUniqueDisplayMap<T>(
  entries: Array<{ item: T; base: string; id: string }>,
): Map<string, T> {
  const counts = new Map<string, number>();
  for (const entry of entries) {
    counts.set(entry.base, (counts.get(entry.base) ?? 0) + 1);
  }

  const result = new Map<string, T>();
  for (const entry of entries) {
    let label = entry.base;
    if ((counts.get(entry.base) ?? 0) > 1 || result.has(label)) {
      label = `${entry.base} [${entry.id.slice(0, 8)}]`;
    }
    if (result.has(label)) {
      label = `${entry.base} [${entry.id}]`;
    }
    result.set(label, entry.item);
  }
  return result;
}

function buildCandidates(items: BitwardenItem[], excludeId?: string): Candidate[] {
  const candidates: Candidate[] = [];

  for (const item of items) {
    if (excludeId && item.id === excludeId) continue;

    if (item.type === 1 && item.login) {
      const identifier = item.login.username?.trim() ?? "";
      const password = item.login.password ?? "";
      if (!identifier || !password) continue;

      const origins = extractItemOrigins(item.login.uris);
      const label = sanitizeInline(item.name || origins[0] || identifier);
      const otp = validateHermesOtp(item.login.totp ?? "");
      const originSummary =
        origins.length === 0
          ? "[no URI]"
          : origins.length === 1
            ? origins[0]
            : `${origins[0]} (+${origins.length - 1})`;
      const otpBadge = otp.value ? " [2FA]" : "";

      candidates.push({
        bwId: item.id,
        kind: "login",
        label,
        origins,
        displayBase: `[login] ${label} — ${sanitizeInline(identifier)} — ${originSummary}${otpBadge}`,
        identifierType: inferIdentifierType(identifier),
        identifier,
        password,
        otpSecret: otp.value,
        otpWarning: otp.warning,
      });
    } else if (item.type === 3 && item.card) {
      const cardNumber = (item.card.number ?? "").replace(/[\s-]+/g, "");
      const expMonth = (item.card.expMonth ?? "").trim();
      const expYear = (item.card.expYear ?? "").trim();
      const cvc = (item.card.code ?? "").trim();
      if (!cardNumber || !expMonth || !expYear || !cvc) continue;

      const label = sanitizeInline(item.name || "Payment card");
      const last4 = cardNumber.slice(-4);
      const cardholder = (item.card.cardholderName ?? "").trim();
      const paymentSecret: Record<string, string> = {
        card_number: cardNumber,
        exp_month: expMonth,
        exp_year: expYear,
        cvc,
        ...(cardholder ? { cardholder_name: cardholder } : {}),
      };

      candidates.push({
        bwId: item.id,
        kind: "payment",
        label,
        origins: [],
        displayBase: `[payment] ${label} — •••• ${last4}`,
        paymentSecret,
      });
    } else if (item.type === 4 && item.identity) {
      const line1 = (item.identity.address1 ?? "").trim();
      const line2 = (item.identity.address2 ?? "").trim();
      const city = (item.identity.city ?? "").trim();
      const state = (item.identity.state ?? "").trim();
      const postal = (item.identity.postalCode ?? "").trim();
      const country = (item.identity.country ?? "").trim();
      if (!line1 || !city || !postal || !country) continue;

      const label = sanitizeInline(item.name || `${city}, ${country}`);
      const addressSecret: Record<string, string> = {
        address_line1: line1,
        city,
        postal_code: postal,
        country,
        ...(line2 ? { address_line2: line2 } : {}),
        ...(state ? { state } : {}),
      };

      candidates.push({
        bwId: item.id,
        kind: "address",
        label,
        origins: [],
        displayBase: `[address] ${label} — ${sanitizeInline(city)}, ${sanitizeInline(country)}`,
        addressSecret,
      });
    }
  }

  candidates.sort((a, b) =>
    a.label.localeCompare(b.label, undefined, { sensitivity: "base" }) ||
    a.kind.localeCompare(b.kind) ||
    a.displayBase.localeCompare(b.displayBase),
  );

  return candidates;
}

async function selectCandidates(candidates: Candidate[]): Promise<Candidate[]> {
  if (candidates.length === 0) {
    throw new Error("No supported credentials (logins, cards, or addresses) found in Bitwarden.");
  }

  const displayMap = buildUniqueDisplayMap(
    candidates.map((item) => ({ item, base: item.displayBase, id: item.bwId })),
  );
  const input = `${Array.from(displayMap.keys()).join("\n")}\n`;

  const result = await runGum(
    [
      "filter",
      "--no-limit",
      "--height=20",
      "--placeholder=Search Bitwarden credentials...",
      "--header=Select credentials for Hermes (Tab to toggle multiple, Enter to confirm)",
    ],
    input,
  );

  if (result.exitCode !== 0) {
    return [];
  }

  const selected: Candidate[] = [];
  for (const line of result.stdout.split(/\r?\n/)) {
    if (!line) continue;
    const item = displayMap.get(line);
    if (item) selected.push(item);
  }
  return selected;
}

async function resolveSelectedEntries(
  selected: Candidate[],
): Promise<ResolvedVaultEntry[]> {
  const resolved: ResolvedVaultEntry[] = [];

  for (const candidate of selected) {
    let targetOrigins: string[] = [];

    if (candidate.kind === "login") {
      if (candidate.origins.length === 1) {
        targetOrigins = [candidate.origins[0]];
      } else if (candidate.origins.length > 1) {
        if (isInteractiveTty()) {
          const pick = await runGum([
            "choose",
            "--no-limit",
            `--selected=${candidate.origins[0]}`,
            `--header=Select site origin(s) for "${candidate.label}" (Space to toggle, Enter to confirm):`,
            ...candidate.origins,
          ]);
          if (pick.exitCode === 0) {
            targetOrigins = pick.stdout
              .split(/\r?\n/)
              .map((line) => line.trim())
              .filter(Boolean);
          }
          if (targetOrigins.length === 0) {
            console.error(`Skipped "${candidate.label}": no site origin selected.`);
            continue;
          }
        } else {
          targetOrigins = [candidate.origins[0]];
        }
      } else {
        const rawOrigin = await promptText(
          `Site origin for login "${candidate.label}" (leave empty to skip):`,
          "https://example.com",
        );
        const normalized = rawOrigin ? normalizeOrigin(rawOrigin) : null;
        if (!normalized) {
          console.error(
            `Skipped "${candidate.label}": Hermes requires a valid site origin (e.g. https://example.com) for login items.`,
          );
          continue;
        }
        targetOrigins = [normalized];
      }

      for (const origin of targetOrigins) {
        resolved.push({
          kind: "login",
          label: candidate.label,
          origin,
          identifierType: candidate.identifierType,
          identifier: candidate.identifier,
          hasOtp: Boolean(candidate.otpSecret),
          secret: {
            identifier_type: candidate.identifierType!,
            identifier: candidate.identifier!,
            password: candidate.password!,
            ...(candidate.otpSecret ? { otp_secret: candidate.otpSecret } : {}),
          },
          warning: candidate.otpWarning,
        });
      }
    } else {
      const rawOrigin = await promptText(
        `Checkout site origin for ${candidate.kind} "${candidate.label}" (required by Hermes autofill, leave empty to skip):`,
        "https://example.com",
      );
      const normalized = rawOrigin ? normalizeOrigin(rawOrigin) : null;
      if (!normalized) {
        console.error(
          `Skipped "${candidate.label}": Hermes requires a bound site origin to fill ${candidate.kind} items.`,
        );
        continue;
      }

      resolved.push({
        kind: candidate.kind,
        label: candidate.label,
        origin: normalized,
        hasOtp: false,
        secret:
          candidate.kind === "payment"
            ? { ...candidate.paymentSecret! }
            : { ...candidate.addressSecret! },
      });
    }
  }

  return resolved;
}

class CookieJar {
  private cookies = new Map<string, string>();

  ingest(response: Response): void {
    const rawCookies =
      typeof response.headers.getSetCookie === "function"
        ? response.headers.getSetCookie()
        : [];
    for (const header of rawCookies) {
      const firstPart = header.split(";", 1)[0]?.trim();
      if (!firstPart) continue;
      const eq = firstPart.indexOf("=");
      if (eq <= 0) continue;
      const name = firstPart.slice(0, eq).trim();
      const value = firstPart.slice(eq + 1).trim();
      if (!value) {
        this.cookies.delete(name);
      } else {
        this.cookies.set(name, value);
      }
    }
  }

  headerValue(): string {
    return Array.from(this.cookies.entries())
      .map(([name, value]) => `${name}=${value}`)
      .join("; ");
  }

  get size(): number {
    return this.cookies.size;
  }
}

class HermesVaultClient {
  private readonly baseUrl: string;
  private readonly origin: string;
  private readonly wsUrl: string;
  private readonly jar = new CookieJar();
  private ws: WebSocket | null = null;
  private nextId = 1;
  private pending = new Map<
    number,
    {
      resolve: (value: unknown) => void;
      reject: (reason: Error) => void;
      timer: ReturnType<typeof setTimeout>;
    }
  >();

  constructor(hermesUrl: URL) {
    const normalizedPath = hermesUrl.pathname.replace(/\/+$/, "");
    this.origin = hermesUrl.origin;
    this.baseUrl = `${this.origin}${normalizedPath}`;
    const wsProtocol = hermesUrl.protocol === "https:" ? "wss:" : "ws:";
    this.wsUrl = `${wsProtocol}//${hermesUrl.host}${normalizedPath}/api/ws`;
  }

  private async discoverPasswordProvider(): Promise<string> {
    try {
      const response = await fetch(`${this.baseUrl}/api/auth/providers`, {
        headers: { Accept: "application/json" },
      });
      if (!response.ok) return "basic";
      const data = (await response.json()) as {
        providers?: Array<{ name?: string; supports_password?: boolean }>;
      };
      const passwordProvider = data.providers?.find(
        (provider) => provider.supports_password && provider.name,
      );
      return passwordProvider?.name || "basic";
    } catch {
      return "basic";
    }
  }

  async login(username: string, password: string): Promise<void> {
    const provider = await this.discoverPasswordProvider();
    const response = await fetch(`${this.baseUrl}/auth/password-login`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Origin: this.origin,
      },
      body: JSON.stringify({ provider, username, password }),
    });
    this.jar.ingest(response);

    if (!response.ok) {
      let detail = `HTTP ${response.status}`;
      try {
        const body = (await response.json()) as { detail?: string; error?: string };
        if (body.detail || body.error) detail = `${detail}: ${body.detail || body.error}`;
      } catch {
        // Ignore non-JSON error body.
      }
      throw new Error(
        `Hermes login failed (${scrubSecrets(detail, [password])}). Check your Bitwarden entry for ${this.origin}.`,
      );
    }

    if (this.jar.size === 0) {
      throw new Error("Hermes login succeeded without returning session cookies.");
    }
  }

  private async mintSocketTicket(): Promise<string> {
    const headers = {
      Cookie: this.jar.headerValue(),
      Origin: this.origin,
    };

    let response = await fetch(
      `${this.baseUrl}/api/webapp/socket-ticket?socket=gateway`,
      { method: "POST", headers },
    );
    this.jar.ingest(response);

    if (response.status === 404) {
      response = await fetch(`${this.baseUrl}/api/auth/ws-ticket`, {
        method: "POST",
        headers,
      });
      this.jar.ingest(response);
    }

    if (!response.ok) {
      let detail = `HTTP ${response.status}`;
      try {
        const body = (await response.json()) as { detail?: string; error?: string };
        if (body.detail || body.error) detail = `${detail}: ${body.detail || body.error}`;
      } catch {
        // Ignore non-JSON error body.
      }
      throw new Error(`Failed to mint Hermes WebSocket ticket (${detail}).`);
    }

    const data = (await response.json()) as { ticket?: string };
    if (!data.ticket) {
      throw new Error("Hermes socket ticket response did not include a ticket.");
    }
    return data.ticket;
  }

  async connect(): Promise<void> {
    const ticket = await this.mintSocketTicket();

    await new Promise<void>((resolve, reject) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          try {
            ws.close();
          } catch {
            // Ignore close failure.
          }
          reject(new Error(`Timed out connecting to Hermes gateway at ${this.wsUrl}.`));
        }
      }, DEFAULT_CONNECT_TIMEOUT_MS);

      const ws = new WebSocket(this.wsUrl, {
        protocols: [GATEWAY_WS_PROTOCOL, `${GATEWAY_TICKET_PREFIX}${ticket}`],
        headers: { Origin: this.origin },
      });

      ws.addEventListener("open", () => {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          this.ws = ws;
          resolve();
        }
      });

      ws.addEventListener("message", (event) => {
        this.handleMessage(typeof event.data === "string" ? event.data : String(event.data));
      });

      ws.addEventListener("error", () => {
        const err = new Error(`WebSocket connection to Hermes (${this.origin}) failed.`);
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          reject(err);
        } else {
          this.rejectAllPending(err);
        }
      });

      ws.addEventListener("close", (event) => {
        const reason = event.reason ? ` (${event.reason})` : "";
        const err = new Error(
          `Hermes WebSocket closed unexpectedly with code ${event.code}${reason}.`,
        );
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          reject(err);
        } else {
          this.rejectAllPending(err);
        }
        if (this.ws === ws) {
          this.ws = null;
        }
      });
    });
  }

  private handleMessage(raw: string): void {
    for (const line of raw.split("\n")) {
      const trimmed = line.trim();
      if (!trimmed) continue;
      let frame: {
        id?: number;
        result?: unknown;
        error?: { code?: number; message?: string };
      };
      try {
        frame = JSON.parse(trimmed);
      } catch {
        continue;
      }
      if (typeof frame.id !== "number") continue;
      const waiter = this.pending.get(frame.id);
      if (!waiter) continue;
      this.pending.delete(frame.id);
      clearTimeout(waiter.timer);
      if (frame.error) {
        waiter.reject(
          new Error(
            frame.error.message || `Hermes RPC error (${frame.error.code ?? "unknown"})`,
          ),
        );
      } else {
        waiter.resolve(frame.result);
      }
    }
  }

  private rejectAllPending(error: Error): void {
    for (const [id, waiter] of this.pending.entries()) {
      clearTimeout(waiter.timer);
      waiter.reject(error);
      this.pending.delete(id);
    }
  }

  async rpc<T>(method: string, params: Record<string, unknown> = {}): Promise<T> {
    if (!this.ws || this.ws.readyState !== WebSocket.OPEN) {
      throw new Error("Not connected to Hermes gateway.");
    }
    const id = this.nextId++;
    const payload = JSON.stringify({ jsonrpc: "2.0", id, method, params });

    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Hermes RPC \`${method}\` timed out.`));
      }, DEFAULT_RPC_TIMEOUT_MS);

      this.pending.set(id, {
        resolve: (value) => resolve(value as T),
        reject,
        timer,
      });

      try {
        this.ws!.send(payload);
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error instanceof Error ? error : new Error(String(error)));
      }
    });
  }

  async close(): Promise<void> {
    if (this.ws) {
      const socket = this.ws;
      this.ws = null;
      this.rejectAllPending(new Error("Hermes WebSocket closed."));
      try {
        socket.close(1000, "done");
      } catch {
        // Ignore close errors.
      }
    }

    if (this.jar.size > 0) {
      try {
        await fetch(`${this.baseUrl}/auth/logout`, {
          method: "POST",
          headers: {
            Cookie: this.jar.headerValue(),
            Origin: this.origin,
          },
          redirect: "manual",
        });
      } catch {
        // Best-effort cleanup only.
      }
    }
  }
}

function identifierMatches(
  existingId: string | null | undefined,
  existingType: string | null | undefined,
  targetId: string | undefined,
  targetType: IdentifierType | undefined,
): boolean {
  if (!existingId || !targetId) return false;
  if (existingType === "email" || targetType === "email") {
    return existingId.trim().toLowerCase() === targetId.trim().toLowerCase();
  }
  return existingId.trim() === targetId.trim();
}

function findMatchingLocalVaultItem(
  existingItems: HermesVaultItemMeta[],
  entry: ResolvedVaultEntry,
): HermesVaultItemMeta | undefined {
  return existingItems.find((existing) => {
    if ((existing.backend ?? "local") !== "local") return false;
    if (existing.kind !== entry.kind) return false;
    const existingOrigin = existing.origin ? normalizeOrigin(existing.origin) : null;
    if (existingOrigin !== entry.origin) return false;
    if (entry.kind === "login") {
      return identifierMatches(
        existing.identifier,
        existing.identifier_type,
        entry.identifier,
        entry.identifierType,
      );
    }
    return existing.label.trim() === entry.label.trim();
  });
}

function buildUpdateSecret(entry: ResolvedVaultEntry): Record<string, string> {
  if (entry.kind === "login") {
    return {
      ...entry.secret,
      // Explicitly clear otp_secret when Bitwarden no longer has TOTP.
      otp_secret: entry.secret.otp_secret ?? "",
    };
  }
  if (entry.kind === "payment") {
    return {
      card_number: entry.secret.card_number,
      cardholder_name: entry.secret.cardholder_name ?? "",
      exp_month: entry.secret.exp_month,
      exp_year: entry.secret.exp_year,
      cvc: entry.secret.cvc,
    };
  }
  return {
    address_line1: entry.secret.address_line1,
    address_line2: entry.secret.address_line2 ?? "",
    city: entry.secret.city,
    state: entry.secret.state ?? "",
    postal_code: entry.secret.postal_code,
    country: entry.secret.country,
  };
}

async function main(): Promise<void> {
  const opts = parseArgs(Bun.argv.slice(2));
  if (opts.help) {
    console.log(usage());
    return;
  }

  let hermesUrl: URL;
  try {
    hermesUrl = new URL(opts.hermesUrl);
    if (hermesUrl.protocol !== "https:" && hermesUrl.protocol !== "http:") {
      throw new Error("URL must use http:// or https://");
    }
  } catch {
    throw new Error(`Invalid Hermes URL: ${opts.hermesUrl}`);
  }

  const bwSession = await ensureBitwardenSession();
  const items = await fetchBitwardenItems(bwSession, opts.sync);

  const hermesCred = opts.dryRun
    ? undefined
    : await findHermesCredential(items, hermesUrl, opts.hermesItem);

  const candidates = buildCandidates(items, hermesCred?.id);
  const selected = await selectCandidates(candidates);
  if (selected.length === 0) {
    console.log("No credentials selected.");
    return;
  }

  const entries = await resolveSelectedEntries(selected);
  if (entries.length === 0) {
    console.log("No valid credentials to send.");
    return;
  }

  if (opts.dryRun) {
    console.log(`Dry run — would send ${entries.length} credential(s) to ${hermesUrl.origin}:`);
    for (const entry of entries) {
      const idPart = entry.identifier ? ` (${entry.identifier})` : "";
      const otpPart = entry.hasOtp ? " [2FA]" : "";
      console.log(`  [${entry.kind}] ${entry.label}${idPart} -> ${entry.origin}${otpPart}`);
      if (entry.warning) {
        console.error(`  Warning (${entry.label}): ${entry.warning}`);
      }
    }
    return;
  }

  const client = new HermesVaultClient(hermesUrl);
  try {
    await client.login(hermesCred!.username, hermesCred!.password);
    await client.connect();

    const listResult = await client.rpc<{ items?: HermesVaultItemMeta[] }>("vault.list", {});
    const existingItems = listResult?.items ?? [];

    let added = 0;
    let updated = 0;
    let failed = 0;

    for (const entry of entries) {
      if (entry.warning) {
        console.error(`Warning (${entry.label}): ${entry.warning}`);
      }
      const existing = findMatchingLocalVaultItem(existingItems, entry);
      try {
        if (existing) {
          const result = await client.rpc<{ id: string }>("vault.update", {
            id: existing.id,
            ...(typeof existing.revision === "number"
              ? { expected_revision: existing.revision }
              : {}),
            label: entry.label,
            origin: entry.origin,
            secret: buildUpdateSecret(entry),
          });
          if (typeof existing.revision === "number") {
            existing.revision += 1;
          }
          existing.label = entry.label;
          updated++;
          console.log(`Updated [${entry.kind}] ${entry.label} (${entry.origin}) -> ${result.id}`);
        } else {
          const result = await client.rpc<{ id: string }>("vault.add", {
            kind: entry.kind,
            label: entry.label,
            origin: entry.origin,
            secret: entry.secret,
          });
          existingItems.push({
            id: result.id,
            kind: entry.kind,
            label: entry.label,
            origin: entry.origin,
            backend: "local",
            identifier: entry.identifier ?? null,
            identifier_type: entry.identifierType ?? null,
            revision: 0,
          });
          added++;
          console.log(`Added [${entry.kind}] ${entry.label} (${entry.origin}) -> ${result.id}`);
        }
      } catch (error) {
        failed++;
        const rawMessage = error instanceof Error ? error.message : String(error);
        const safeMessage = scrubSecrets(rawMessage, [
          hermesCred!.password,
          ...Object.values(entry.secret),
        ]);
        console.error(`Failed [${entry.kind}] ${entry.label} (${entry.origin}): ${safeMessage}`);
      }
    }

    const totalSent = added + updated;
    console.log(
      `Done: ${totalSent} credential(s) synced to ${hermesUrl.origin} (${added} added, ${updated} updated${failed ? `, ${failed} failed` : ""}).`,
    );
    if (failed > 0) {
      process.exitCode = 1;
    }
  } finally {
    await client.close();
  }
}

try {
  await main();
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
}
