import { expect, test } from "bun:test";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Exercise the actual scripts in subprocesses, with isolated fj credentials,
// fake CLIs, and a fetch preload. No real repositories or credentials are used.
const cli = String.raw`#!${process.execPath}
import { readFileSync, writeFileSync } from "node:fs";
import { basename } from "node:path";
const command = basename(Bun.argv[1]);
const args = Bun.argv.slice(2);
const state = JSON.parse(readFileSync(process.env.FJ_TEST_STATE, "utf8"));
const input = args.includes("--input") ? await Bun.stdin.text() : "";
state.events.push({ command, args, ...(input ? { body: JSON.parse(input) } : {}) });
function finish(value, status = 0) {
  writeFileSync(process.env.FJ_TEST_STATE, JSON.stringify(state));
  if (status) console.error(value);
  else if (value !== undefined) console.log(typeof value === "string" ? value : JSON.stringify(value));
  process.exit(status);
}
if (command === "fj") {
  if (args.includes("whoami")) finish("signed in", state.fjAuthFails ? 1 : 0);
  if (args.includes("version")) finish("fj v0.6.0");
  if (args.includes("fork")) { state.forgejoFork = state.newForgejoFork; finish("Forked"); }
  if (args.includes("migrate")) { state.mirror = state.newMirror; finish("Migrated"); }
}
if (command === "fj-from-github") { state.mirror = state.newMirror; finish(); }
if (command === "fj-to-github") finish();
if (command === "gh") {
  if (args[0] === "auth") finish("fake-github-token");
  if (args[0] === "repo" && args[1] === "view") finish(state.upstream);
  if (args[0] === "repo" && args[1] === "create") {
    state.githubRepo = { private: args.includes("--private"), permissions: { admin: !state.createdNonAdmin } }; finish("Created");
  }
  const endpoint = args.find(arg => /^(user$|user\/|repos\/)/.test(arg));
  if (endpoint === "user") finish({ login: "github-user" }, state.ghAuthFails ? 1 : 0);
  if (endpoint === "user/repos") finish([state.githubForks]);
  if (endpoint?.endsWith("/forks")) { state.githubFork = state.newGithubFork; finish(state.githubFork); }
  if (endpoint?.endsWith("/keys")) {
    if (args.includes("POST")) {
      if (state.keyFails) finish("Deploy key rejected (HTTP 403)", 1);
      state.keys.push(input ? JSON.parse(input) : {}); finish({});
    }
    finish([state.keys]);
  }
  if (endpoint === "repos/upstream/project") finish(state.upstream);
  if (endpoint === "repos/github-user/renamed") finish(state.githubFork);
  if (endpoint === "repos/github-user/project" && state.githubFork) {
    if (state.forkNotVisible > 0) { state.forkNotVisible--; finish("Not Found (HTTP 404)", 1); }
    finish(state.githubFork);
  }
  if (state.ghRepoError) finish("GitHub API failed (HTTP " + state.ghRepoError + ")", 1);
  if (!state.githubRepo) finish("Not Found (HTTP 404)", 1);
  finish(state.githubRepo);
}
if (command === "glab") {
  if (args[0] === "config") finish("fake-gitlab-token");
  const endpoint = args.find(arg => /^(user$|projects\/)/.test(arg))?.split("?")[0];
  if (endpoint === "user") finish({ username: "gitlab-user" });
  if (endpoint === "projects/group%2Fsub%2Fproject") finish(state.gitlabUpstream);
  if (endpoint === "projects/10/forks") finish(state.gitlabFork ? [state.gitlabFork] : []);
  if (endpoint === "projects/10/fork") { state.gitlabFork = state.newGitlabFork; finish({ ...state.gitlabFork, import_status: "scheduled" }); }
  if (endpoint === "projects/11") finish(state.gitlabFork);
  if (endpoint === "projects/11/protected_branches/main") finish();
  if (endpoint === "projects/11/deploy_keys") {
    if (!args.includes("POST")) finish(state.keys);
    state.keys.push({}); finish({});
  }
}
finish("Unexpected command: " + command + " " + args.join(" "), 1);
`;

const preload = String.raw`
import { readFileSync, writeFileSync } from "node:fs";
Bun.sleep = async () => {};
globalThis.fetch = async (url, options = {}) => {
  const state = JSON.parse(readFileSync(process.env.FJ_TEST_STATE, "utf8"));
  if (options.headers.Authorization !== "token fake-forgejo-token") throw new Error("Wrong fj credential");
  const path = new URL(url).pathname.replace("/api/v1/", "");
  state.events.push({ api: path, method: options.method ?? "GET", ...(options.body ? { body: JSON.parse(options.body) } : {}) });
  let value;
  let status = 200;
  if (path === "user") value = { login: "forgejo-user" };
  else if (path === "repos/owner/project") { value = state.forgejoRepo; status = state.forgejoStatus ?? 200; }
  else if (path === "repos/mirror/project") { value = state.mirror; status = value ? 200 : 404; }
  else if (path === "repos/forgejo-user/project") { value = state.forgejoFork; status = value ? 200 : 404; }
  else if (path === "repos/forgejo-user/project/branches") {
    value = state.forkBranches.slice((Number(new URL(url).searchParams.get("page")) - 1) * 50).slice(0, 50).map(name => ({ name }));
  } else if (path.startsWith("repos/forgejo-user/project/branches/") && options.method === "DELETE") {
    const name = decodeURIComponent(path.slice("repos/forgejo-user/project/branches/".length));
    state.forkBranches = state.forkBranches.filter(branch => branch !== name);
    status = 204;
  }
  else if (path.endsWith("/push_mirrors-sync")) value = undefined;
  else if (path.endsWith("/push_mirrors")) {
    if (options.method === "POST") {
      value = { remote_address: "git@github.com:github-user/project.git", public_key: "ssh-ed25519 AAAATEST mirror" };
      state.mirrors.push(value);
    } else value = new URL(url).searchParams.get("page") === "1" ? state.mirrors : [];
  } else throw new Error("Unexpected endpoint: " + path);
  writeFileSync(process.env.FJ_TEST_STATE, JSON.stringify(state));
  return new Response(value === undefined ? null : JSON.stringify(value), { status });
};
`;

const defaults = () => ({
  events: [] as any[],
  forgejoRepo: { private: false, permissions: { admin: true } },
  githubRepo: { private: false, permissions: { admin: true } },
  mirrors: [] as any[],
  keys: [] as any[],
  upstream: { id: 1, name: "project", full_name: "upstream/project", owner: { login: "upstream" }, private: false, isPrivate: false, url: "https://github.com/upstream/project" },
  newMirror: { id: 2, mirror: true, private: false, original_url: "https://github.com/upstream/project.git" },
  newForgejoFork: { id: 3, full_name: "forgejo-user/project", fork: true, private: false, default_branch: "main", parent: { id: 2 } },
  forkBranches: ["main", "feature/a#1", ...Array.from({ length: 50 }, (_, i) => `b${i}`)],
  newGithubFork: { id: 4, full_name: "github-user/project", fork: true, private: false, source: { id: 1 } },
  githubForks: [] as any[],
  gitlabUpstream: { id: 10, path: "project", path_with_namespace: "group/sub/project", visibility: "public", default_branch: "main", namespace: { full_path: "group/sub" } },
  newGitlabFork: { id: 11, path_with_namespace: "gitlab-user/project", visibility: "public", import_status: "finished", ssh_url_to_repo: "git@gitlab.test:gitlab-user/project.git" },
});

async function run(script: string, changes: object = {}, args?: string[]) {
  const dir = await mkdtemp(join(tmpdir(), "fj-github-test-"));
  try {
    const bin = join(dir, "bin");
    const data = join(dir, "data");
    await mkdir(bin);
    await mkdir(join(data, "forgejo-cli"), { recursive: true });
    await writeFile(join(data, "forgejo-cli/keys.json"), JSON.stringify({ hosts: { "forgejo.test": { type: "Application", token: "fake-forgejo-token" } } }));
    await writeFile(join(dir, "state.json"), JSON.stringify({ ...defaults(), ...changes }));
    await writeFile(join(dir, "preload.mjs"), preload);
    for (const command of ["fj", "gh", "glab", "fj-from-github", "fj-to-github"]) {
      await writeFile(join(bin, command), cli, { mode: 0o755 });
    }
    const proc = Bun.spawn([
      process.execPath, "--preload", join(dir, "preload.mjs"),
      new URL(`../${script}.mts`, import.meta.url).pathname,
      ...(args ?? (script === "fj-to-github"
        ? ["forgejo.test/owner/project", "github-user/project"]
        : script === "fj-from-github" ? ["upstream/project", "forgejo.test"] : ["upstream/project", "forgejo.test"])),
    ], {
      env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, XDG_DATA_HOME: data, FJ_TEST_STATE: join(dir, "state.json") },
      stdout: "pipe", stderr: "pipe",
    });
    const [stdout, stderr, exitCode] = await Promise.all([
      new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited,
    ]);
    const state = JSON.parse(await readFile(join(dir, "state.json"), "utf8"));
    return { exitCode, stdout, stderr, state, events: state.events as any[] };
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

const mutations = (events: any[]) => events.filter(event => event.method === "POST" || event.method === "DELETE"
  || event.command === "fj-from-github" || event.command === "fj-to-github"
  || event.args?.includes("create") || event.args?.includes("fork") || event.args?.includes("POST"));

test("creates a scheduled/on-commit SSH mirror, writable key, then queues the first push", async () => {
  const result = await run("fj-to-github");
  expect(result.exitCode).toBe(0);
  const writes = mutations(result.events);
  expect(writes.map(event => event.api ?? event.command)).toEqual(["repos/owner/project/push_mirrors", "gh", "repos/owner/project/push_mirrors-sync"]);
  expect(writes[0].body).toEqual({ remote_address: "git@github.com:github-user/project.git", interval: "8h", sync_on_commit: true, use_ssh: true });
  expect(writes[1].body.read_only).toBe(false);
  expect(result.stdout).not.toContain("fake-forgejo-token");
});

for (const [label, changes] of [
  ["missing Forgejo repo", { forgejoStatus: 404 }],
  ["Forgejo authentication failure", { fjAuthFails: true }],
  ["Forgejo non-admin", { forgejoRepo: { permissions: { admin: false } } }],
  ["GitHub non-admin", { githubRepo: { permissions: { admin: false } } }],
  ["GitHub authentication failure", { ghAuthFails: true }],
  ["GitHub API forbidden", { ghRepoError: 403 }],
  ["GitHub API server error", { ghRepoError: 500 }],
] as const) {
  test(`aborts without mutations on ${label}`, async () => {
    const result = await run("fj-to-github", changes);
    expect(result.exitCode).toBe(1);
    expect(mutations(result.events)).toEqual([]);
  });
}

test("creates a missing GitHub repo with the source's privacy and checks admin access", async () => {
  const result = await run("fj-to-github", { githubRepo: null, forgejoRepo: { private: true, permissions: { admin: true } } });
  expect(result.exitCode).toBe(0);
  expect(mutations(result.events)[0].args).toEqual(["repo", "create", "github.com/github-user/project", "--private"]);
  const denied = await run("fj-to-github", { githubRepo: null, createdNonAdmin: true });
  expect(denied.exitCode).toBe(1);
  expect(mutations(denied.events)).toHaveLength(1);
});

test("rejects a public GitHub target for a private source before configuring or reusing mirrors", async () => {
  for (const mirrors of [[], [{ remote_address: "git@github.com:github-user/project.git", public_key: "ssh-ed25519 AAAATEST forgejo" }]]) {
    const result = await run("fj-to-github", {
      forgejoRepo: { private: true, permissions: { admin: true } },
      mirrors,
      keys: [{ key: "ssh-ed25519 AAAATEST", read_only: false }],
    });
    expect(result.exitCode).toBe(1);
    expect(result.stderr).toContain("Make the GitHub repository private before retrying");
    expect(mutations(result.events)).toEqual([]);
  }
});

test("allows a private source to mirror to an existing private GitHub target", async () => {
  const result = await run("fj-to-github", {
    forgejoRepo: { private: true, permissions: { admin: true } },
    githubRepo: { private: true, permissions: { admin: true } },
  });
  expect(result.exitCode).toBe(0);
  expect(mutations(result.events).at(-1).api).toBe("repos/owner/project/push_mirrors-sync");
});

test("reuses a mirror and deploy key, comparing key material without comments", async () => {
  const result = await run("fj-to-github", {
    mirrors: [{ remote_address: "ssh://git@github.com/github-user/project.git", public_key: "ssh-ed25519 AAAATEST forgejo" }],
    keys: [{ key: "ssh-ed25519 AAAATEST github", read_only: false }],
  });
  expect(result.exitCode).toBe(0);
  expect(mutations(result.events).map(event => event.api)).toEqual(["repos/owner/project/push_mirrors-sync"]);
});

test("aborts on an existing read-only key or a mirror without an SSH key", async () => {
  for (const public_key of ["ssh-ed25519 AAAATEST forgejo", undefined]) {
    const result = await run("fj-to-github", {
      mirrors: [{ remote_address: "git@github.com:github-user/project.git", public_key }],
      keys: [{ key: "ssh-ed25519 AAAATEST", read_only: true }],
    });
    expect(result.exitCode).toBe(1);
    expect(mutations(result.events)).toEqual([]);
  }
});

test("does not queue a push if GitHub rejects the deploy key", async () => {
  const result = await run("fj-to-github", { keyFails: true });
  expect(result.exitCode).toBe(1);
  expect(result.events.some(event => event.api?.endsWith("push_mirrors-sync"))).toBe(false);
});

test("mirrors upstream and creates only the Forgejo fork by default", async () => {
  const result = await run("fj-fork");
  expect(result.exitCode).toBe(0);
  const writes = mutations(result.events);
  expect(writes.filter(event => event.command).map(event => event.command)).toEqual(["fj-from-github", "fj"]);
  expect(writes[0].args).toEqual(["upstream/project", "forgejo.test"]);
  expect(writes[1].args).toEqual(["-H", "forgejo.test", "repo", "fork", "mirror/project"]);
  expect(writes.slice(2).every(event => event.method === "DELETE")).toBe(true);
  expect(result.state.forkBranches).toEqual(["main"]);
  expect(result.events.some(event => event.command === "fj-to-github")).toBe(false);
  expect(result.events.some(event => event.command === "gh" && event.args?.includes("user"))).toBe(false);
  expect(result.stdout).toContain("https://forgejo.test/forgejo-user/project");
});

test("resumes an existing Forgejo fork without touching GitHub", async () => {
  const data = defaults();
  const result = await run("fj-fork", {
    mirror: data.newMirror,
    forgejoFork: data.newForgejoFork,
  });
  expect(result.exitCode).toBe(0);
  expect(mutations(result.events)).toEqual([]);
});

test("allows mirroring and forking your own GitHub repo on Forgejo, but rejects --square", async () => {
  const data = defaults();
  const ownRepo = { upstream: { ...data.upstream, owner: { login: "github-user" } } };
  const forgejoOnly = await run("fj-fork", ownRepo);
  expect(forgejoOnly.exitCode).toBe(0);
  expect(mutations(forgejoOnly.events).filter(event => event.command).map(event => event.command)).toEqual(["fj-from-github", "fj"]);

  const square = await run("fj-fork", ownRepo, ["--square", "upstream/project", "forgejo.test"]);
  expect(square.exitCode).toBe(1);
  expect(square.stderr).toContain("Cannot create a personal GitHub fork of your own repository");
  expect(mutations(square.events)).toEqual([]);
});

test("builds the fork square in order with --square and uses each authenticated user's identity", async () => {
  const result = await run("fj-fork", {}, ["--square", "upstream/project", "forgejo.test"]);
  expect(result.exitCode).toBe(0);
  const writes = mutations(result.events);
  expect(writes.filter(event => event.command).map(event => event.command)).toEqual(["fj-from-github", "fj", "gh", "fj-to-github"]);
  expect(writes[0].args).toEqual(["upstream/project", "forgejo.test"]);
  expect(writes[1].args).toEqual(["-H", "forgejo.test", "repo", "fork", "mirror/project"]);
  // The new Forgejo fork keeps only its default branch, across branch pages, before GitHub is touched.
  expect(writes.slice(2, -2).every(event => event.method === "DELETE")).toBe(true);
  expect(result.state.forkBranches).toEqual(["main"]);
  expect(writes.at(-2).args).toContain("default_branch_only=true");
  expect(writes.at(-1).args).toEqual(["forgejo.test/forgejo-user/project", "github-user/project"]);
});

test("resumes an existing square with trailing --square and locates a renamed GitHub fork", async () => {
  const data = defaults();
  const result = await run("fj-fork", {
    mirror: data.newMirror, forgejoFork: data.newForgejoFork,
    githubForks: [{ full_name: "github-user/renamed", fork: true }],
    githubFork: { ...data.newGithubFork, full_name: "github-user/renamed" },
  }, ["upstream/project", "forgejo.test", "--square"]);
  expect(result.exitCode).toBe(0);
  expect(mutations(result.events)).toHaveLength(1);
  expect(mutations(result.events)[0].args[1]).toBe("github-user/renamed");
});

test("rejects an existing public pull mirror for a private GitHub upstream before forking", async () => {
  const data = defaults();
  const result = await run("fj-fork", {
    upstream: { ...data.upstream, private: true, isPrivate: true },
    mirror: data.newMirror,
  });
  expect(result.exitCode).toBe(1);
  expect(result.stderr).toContain("Make the mirror private before retrying");
  expect(mutations(result.events)).toEqual([]);
});

test("resumes a private fork square with a private pull mirror", async () => {
  const data = defaults();
  const result = await run("fj-fork", {
    upstream: { ...data.upstream, private: true, isPrivate: true },
    mirror: { ...data.newMirror, private: true },
    forgejoFork: { ...data.newForgejoFork, private: true },
    githubForks: [{ ...data.newGithubFork, private: true }],
    githubFork: { ...data.newGithubFork, private: true },
  }, ["--square", "upstream/project", "forgejo.test"]);
  expect(result.exitCode).toBe(0);
  expect(mutations(result.events)).toHaveLength(1);
  expect(mutations(result.events)[0].command).toBe("fj-to-github");
});

test("waits for an asynchronous GitHub fork before configuring the push mirror", async () => {
  const result = await run("fj-fork", { forkNotVisible: 2 }, ["--square", "upstream/project", "forgejo.test"]);
  expect(result.exitCode).toBe(0);
  expect(result.events.filter(event => event.args?.includes("repos/github-user/project"))).toHaveLength(3);
  expect(result.events.at(-1).command).toBe("fj-to-github");
});

test("rejects collisions in the mirror namespace and in the Forgejo user's namespace", async () => {
  for (const changes of [
    { mirror: { ...defaults().newMirror, original_url: "https://github.com/other/project" } },
    { mirror: defaults().newMirror, forgejoFork: { ...defaults().newForgejoFork, parent: { id: 999 } } },
  ]) {
    const result = await run("fj-fork", changes);
    expect(result.exitCode).toBe(1);
    expect(mutations(result.events)).toEqual([]);
  }
});

const gitlabUrl = "https://gitlab.test/group/sub/project";
const gitlabMirror = { id: 2, mirror: true, private: false, original_url: `${gitlabUrl}.git` };

test("mirrors a public GitLab project without a token and never calls gh", async () => {
  // A browser URL with a page suffix resolves to the same project.
  const result = await run("fj-fork", { newMirror: gitlabMirror }, [`${gitlabUrl}/-/tree/main`, "forgejo.test"]);
  expect(result.exitCode).toBe(0);
  const calls = result.events.filter(event => event.command);
  expect(calls.some(event => event.command === "gh" || event.command.startsWith("fj-"))).toBe(false);
  expect(calls.filter(event => event.command === "glab").map(event => event.args)).toEqual([
    ["api", "--hostname", "gitlab.test", "projects/group%2Fsub%2Fproject"],
  ]);
  expect(calls.find(event => event.args.includes("migrate")).args).toEqual(
    ["-H", "forgejo.test", "repo", "migrate", "--mirror", "--service=gitlab", gitlabUrl, "mirror/project"],
  );
  expect(result.state.forkBranches).toEqual(["main"]);
  expect(result.stdout).toContain("https://forgejo.test/forgejo-user/project");
});

test("mirrors a private GitLab project privately with glab's token, and rejects a GitHub mirror of the same name", async () => {
  const gitlabUpstream = { ...defaults().gitlabUpstream, visibility: "internal" };
  const result = await run("fj-fork", { gitlabUpstream, newMirror: { ...gitlabMirror, private: true } }, [gitlabUrl, "forgejo.test"]);
  expect(result.exitCode).toBe(0);
  const migrate = result.events.find(event => event.args?.includes("migrate")).args;
  expect(migrate).toContain("--private");
  expect(migrate).toContain("--token");
  expect(result.stdout + result.stderr).not.toContain("fake-gitlab-token");

  const collision = await run("fj-fork", { mirror: defaults().newMirror }, [gitlabUrl, "forgejo.test"]);
  expect(collision.exitCode).toBe(1);
  expect(mutations(collision.events)).toEqual([]);
});

test("builds a GitLab fork square: single-branch fork, unprotected default branch, writable deploy key, then sync", async () => {
  const result = await run("fj-fork", { newMirror: gitlabMirror }, ["--square", `${gitlabUrl}.git`, "forgejo.test"]);
  expect(result.exitCode).toBe(0);
  const glab = result.events.filter(event => event.command === "glab").map(event => event.args.slice(3));
  expect(glab).toEqual([
    ["projects/group%2Fsub%2Fproject"],
    ["user"],
    ["--method", "GET", "projects/10/forks", "-f", "owned=true"],
    ["--method", "POST", "projects/10/fork", "-f", "branches=main"],
    ["projects/11"], // the new fork is polled until its import finishes
    ["--method", "DELETE", "projects/11/protected_branches/main"],
    ["projects/11/deploy_keys?per_page=100"],
    ["--method", "POST", "projects/11/deploy_keys", "-f", "title=Forgejo push mirror: forgejo.test/forgejo-user/project", "-f", "key=ssh-ed25519 AAAATEST mirror", "-F", "can_push=true"],
  ]);
  const posts = result.events.filter(event => event.method === "POST");
  expect(posts.map(event => event.api)).toEqual(["repos/forgejo-user/project/push_mirrors", "repos/forgejo-user/project/push_mirrors-sync"]);
  expect(posts[0].body).toEqual({ remote_address: "git@gitlab.test:gitlab-user/project.git", interval: "8h", sync_on_commit: true, use_ssh: true });
  expect(result.events.at(-1).api).toBe("repos/forgejo-user/project/push_mirrors-sync");
  expect(result.events.some(event => event.command === "gh" || event.command === "fj-to-github")).toBe(false);
  expect(result.stdout).toContain("https://gitlab.test/gitlab-user/project");
});

test("resumes a GitLab square without forking, unprotecting, or adding keys, and rejects your own namespace", async () => {
  const data = defaults();
  const existing = {
    mirror: gitlabMirror, forgejoFork: data.newForgejoFork, gitlabFork: data.newGitlabFork,
    mirrors: [{ remote_address: "git@gitlab.test:gitlab-user/project.git", public_key: "ssh-ed25519 AAAATEST forgejo" }],
  };
  const result = await run("fj-fork", { ...existing, keys: [{ key: "ssh-ed25519 AAAATEST gitlab", can_push: true }] }, ["--square", gitlabUrl, "forgejo.test"]);
  expect(result.exitCode).toBe(0);
  expect(result.events.filter(event => event.args?.includes("POST") || event.args?.includes("DELETE"))).toEqual([]);
  expect(mutations(result.events).map(event => event.api)).toEqual(["repos/forgejo-user/project/push_mirrors-sync"]);

  const readOnly = await run("fj-fork", { ...existing, keys: [{ key: "ssh-ed25519 AAAATEST", can_push: false }] }, ["--square", gitlabUrl, "forgejo.test"]);
  expect(readOnly.exitCode).toBe(1);
  expect(mutations(readOnly.events)).toEqual([]);

  const own = await run("fj-fork", { gitlabUpstream: { ...data.gitlabUpstream, namespace: { full_path: "GitLab-User" } } }, ["--square", gitlabUrl, "forgejo.test"]);
  expect(own.exitCode).toBe(1);
  expect(own.stderr).toContain("Cannot create a personal GitLab fork of your own repository");
  expect(mutations(own.events)).toEqual([]);
});

test("prints help for fj-fork without invoking any CLI", async () => {
  const result = await run("fj-fork", {}, ["--help"]);
  expect(result.exitCode).toBe(0);
  expect(result.stdout).toContain("Usage: fj-fork [--square]");
  expect(result.events).toEqual([]);
});

test("rejects invalid references and unknown flags before invoking any CLI", async () => {
  for (const [script, args] of [
    ["fj-to-github", ["https://forgejo.test/owner/project", "github-user/project"]],
    ["fj-to-github", ["forgejo.test/owner/..", "github-user/project"]],
    ["fj-fork", ["upstream/project", "https://forgejo.test"]],
    ["fj-fork", ["--unknown", "upstream/project"]],
    ["fj-fork", ["--square"]],
    ["fj-fork", ["http://gitlab.test/group/project"]],
    ["fj-fork", ["https://gitlab.test/project"]],
  ] as const) {
    const result = await run(script, {}, [...args]);
    expect(result.exitCode).toBe(1);
    expect(result.events).toEqual([]);
    if (args.includes("--unknown")) {
      expect(result.stderr).toContain("--unknown");
      expect(result.stderr).toContain("Usage: fj-fork");
    }
  }
});

test("keeps private GitHub upstreams private when creating the pull mirror", async () => {
  const result = await run("fj-from-github", { upstream: { ...defaults().upstream, isPrivate: true } });
  expect(result.exitCode).toBe(0);
  expect(result.events.find(event => event.command === "fj").args).toContain("--private");
});
