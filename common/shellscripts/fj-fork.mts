#!/usr/bin/env bun

import { $ } from "bun";
import { homedir } from "node:os";
import { join } from "node:path";
import { parseArgs } from "node:util";

type Repository = {
  id: number;
  name: string;
  full_name: string;
  fork: boolean;
  private: boolean;
  default_branch?: string;
  mirror?: boolean;
  original_url?: string;
  parent?: { id: number };
  source?: { id: number };
  owner: { login: string };
};

type PushMirror = {
  remote_address: string;
  public_key?: string;
};

type GitlabProject = {
  id: number;
  path: string;
  path_with_namespace: string;
  visibility: string;
  ssh_url_to_repo: string;
  default_branch?: string;
  import_status?: string;
  namespace: { full_path: string };
};

// Scripts are installed as separate Nix store files, without sibling imports.
async function forgejoApi(host: string) {
  await $`fj -H ${host} whoami`.quiet();
  const keys = await Bun.file(
    join(process.env.XDG_DATA_HOME || join(homedir(), ".local/share"), "forgejo-cli/keys.json"),
  ).json();
  const apiHost = keys.aliases?.[host] ?? host;
  const token = keys.hosts?.[apiHost]?.token;
  if (!token) throw new Error(`No fj authentication found for ${host}.`);
  const version = (await $`fj version`.quiet().text()).trim().replace(/^fj v/, "");

  return async function request<T>(path: string, allowMissing = false, method = "GET", body?: object): Promise<T | null> {
    const response = await fetch(`https://${apiHost}/api/v1/${path}`, {
      method,
      redirect: "error",
      headers: {
        Authorization: `token ${token}`,
        ...(body && { "Content-Type": "application/json" }),
        "User-Agent": `forgejo-cli/${version} (https://codeberg.org/forgejo-contrib/forgejo-cli/)`,
      },
      body: body && JSON.stringify(body),
    });
    if (allowMissing && response.status === 404) return null;
    if (!response.ok) throw new Error(`Forgejo ${path} failed (HTTP ${response.status}).`);
    const text = await response.text();
    return text ? JSON.parse(text) as T : null;
  };
}

async function main() {
  const usage = "Usage: fj-fork [--square] <github-owner>/<repo>|<gitlab-url> [forgejo-host]";
  let parsed;
  try {
    parsed = parseArgs({
      args: Bun.argv.slice(2),
      options: {
        square: { type: "boolean", default: false },
        help: { type: "boolean", short: "h", default: false },
      },
      allowPositionals: true,
    });
  } catch (error) {
    throw new Error(`${error instanceof Error ? error.message : String(error)}\n${usage}`);
  }
  if (parsed.values.help) {
    console.log(`${usage}\n\nMirror upstream on Forgejo and fork its default branch under your Forgejo account.\nWith --square, also fork its default branch on GitHub or GitLab and push-mirror your Forgejo fork to it.\nAn https URL on any host other than github.com is a GitLab project and uses glab instead of gh.\nForgejo host defaults to git.fryuni.dev. Requires fj and, for GitHub, gh, fj-from-github, and (with --square) fj-to-github.`);
    return;
  }
  const { square } = parsed.values;
  const positionals = parsed.positionals;
  const [upstream = "", host = "git.fryuni.dev"] = positionals;
  // URLs may be pasted from the browser: drop GitLab's /-/ page suffix, a trailing slash, and .git.
  const url = URL.parse(upstream);
  const originalRef = url
    ? url.pathname.replace(/\/-\/.*$/, "").replace(/\/$/, "").replace(/\.git$/, "").slice(1)
    : upstream;
  const gitlabHost = url && url.host !== "github.com" ? url.host : undefined;
  if (positionals.length < 1 || positionals.length > 2
    || (url && url.protocol !== "https:")
    || !(gitlabHost ? /^[\w.-]+(?:\/[\w.-]+)+$/ : /^[\w-]+\/[\w.-]+$/).test(originalRef)
    || !/^[\w.-]+(?::\d+)?$/.test(host)
    || [".", ".."].includes(host)
    || originalRef.split("/").some(part => [".", ".."].includes(part))) {
    throw new Error(usage);
  }

  const forge = gitlabHost ? "GitLab" : "GitHub";
  const glab = (...args: string[]) => $`glab api --hostname ${gitlabHost!} ${args}`.quiet();
  const project: GitlabProject | undefined = gitlabHost
    && await glab(`projects/${encodeURIComponent(originalRef)}`).json();
  const original: Omit<Repository, "fork"> = project
    ? {
      id: project.id,
      name: project.path,
      full_name: project.path_with_namespace,
      private: project.visibility !== "public",
      owner: { login: project.namespace.full_path },
    }
    : await $`gh api --hostname github.com repos/${originalRef}`.quiet().json();
  const originalUrl = `https://${gitlabHost ?? "github.com"}/${original.full_name}`;
  if (square) {
    const login: string = gitlabHost
      ? (await glab("user").json()).username
      : (await $`gh api --hostname github.com user`.quiet().json()).login;
    if (original.owner.login.toLowerCase() === login.toLowerCase()) {
      throw new Error(`Cannot create a personal ${forge} fork of your own repository ${original.full_name}.`);
    }
  }

  const api = await forgejoApi(host);
  const forgejoUser = await api<{ login: string }>("user");
  if (!forgejoUser) throw new Error(`Cannot resolve the authenticated Forgejo user on ${host}.`);
  const mirrorRef = `mirror/${original.name}`;
  let mirror = await api<Repository>(`repos/${mirrorRef}`, true);
  if (!mirror) {
    if (!gitlabHost) {
      await $`fj-from-github ${original.full_name} ${host}`;
    } else if (original.private) {
      const token = await $`glab config get token --host ${gitlabHost}`.quiet().arrayBuffer();
      if (!token.byteLength) throw new Error(`No glab token found for ${gitlabHost}.`);
      await $`fj -H ${host} repo migrate --mirror --service=gitlab --private --token ${originalUrl} ${mirrorRef} <${token}`;
    } else {
      // Public projects mirror anonymously, so glab's token is not stored in Forgejo.
      await $`fj -H ${host} repo migrate --mirror --service=gitlab ${originalUrl} ${mirrorRef}`;
    }
    mirror = await api<Repository>(`repos/${mirrorRef}`);
  }
  const normalizeUrl = (url: string) => url.replace(/\/$/, "").replace(/\.git$/, "").toLowerCase();
  if (!mirror?.mirror || normalizeUrl(mirror.original_url ?? "") !== normalizeUrl(originalUrl)) {
    throw new Error(`${host}/${mirrorRef} is not a pull mirror of ${originalUrl}.`);
  }
  if (original.private && mirror.private !== true) {
    throw new Error(`Private upstream ${original.full_name} has a public Forgejo mirror at ${host}/${mirrorRef}. Make the mirror private before retrying.`);
  }

  const forgejoForkRef = `${forgejoUser.login}/${original.name}`;
  let forgejoFork = await api<Repository>(`repos/${forgejoForkRef}`, true);
  const forgejoForkCreated = !forgejoFork;
  if (!forgejoFork) {
    await $`fj -H ${host} repo fork ${mirrorRef}`;
    forgejoFork = await api<Repository>(`repos/${forgejoForkRef}`);
  }
  if (!forgejoFork?.fork || forgejoFork.parent?.id !== mirror.id) {
    throw new Error(`${host}/${forgejoForkRef} is not a fork of ${mirrorRef}.`);
  }
  if (forgejoForkCreated) {
    // Forgejo's fork API lacks the web UI's single-branch option, so prune the new fork
    // to its default branch (and keep any push mirror from copying every upstream branch).
    const defaultBranch = forgejoFork.default_branch;
    if (!defaultBranch) throw new Error(`Cannot resolve the default branch of ${host}/${forgejoForkRef}.`);
    const branches: string[] = [];
    for (let page = 1; ; page++) {
      const batch = await api<{ name: string }[]>(`repos/${forgejoForkRef}/branches?page=${page}&limit=50`);
      if (!batch?.length) break;
      branches.push(...batch.map(branch => branch.name));
    }
    for (const branch of branches.filter(name => name !== defaultBranch)) {
      const path = branch.split("/").map(encodeURIComponent).join("/");
      await api(`repos/${forgejoForkRef}/branches/${path}`, false, "DELETE");
    }
  }

  if (!square) {
    console.log(`Fork ready: work in https://${host}/${forgejoFork.full_name}.`);
    return;
  }

  if (project) {
    let [gitlabFork]: GitlabProject[] = await glab("--method", "GET", `projects/${project.id}/forks`, "-f", "owned=true").json();
    const gitlabForkCreated = !gitlabFork;
    gitlabFork ??= await glab("--method", "POST", `projects/${project.id}/fork`, "-f", `branches=${project.default_branch ?? ""}`).json();
    // Fork creation is asynchronous. Wait for the import before pushing into it.
    for (let attempt = 0; ["scheduled", "started"].includes(gitlabFork.import_status ?? ""); attempt++) {
      if (attempt >= 59) throw new Error("GitLab fork did not become available within five minutes. Rerun to resume.");
      await Bun.sleep(5000);
      gitlabFork = await glab(`projects/${gitlabFork.id}`).json();
    }
    if (gitlabFork.import_status === "failed") throw new Error(`GitLab failed to fork ${original.full_name}.`);
    const gitlabForkUrl = `https://${gitlabHost}/${gitlabFork.path_with_namespace}`;
    if (forgejoFork.private && gitlabFork.visibility === "public") {
      throw new Error(`Cannot mirror private repository ${host}/${forgejoFork.full_name} to public GitLab project ${gitlabForkUrl}. Make the GitLab project private before retrying.`);
    }
    if (gitlabForkCreated && project.default_branch) {
      // GitLab protects a fork's default branch, which rejects both deploy keys and the
      // mirror's force pushes. Unprotect it so the mirror can keep it in sync, as on GitHub.
      const result = await glab("--method", "DELETE", `projects/${gitlabFork.id}/protected_branches/${encodeURIComponent(project.default_branch)}`).nothrow();
      if (result.exitCode !== 0 && !/\(HTTP 404\)/.test(result.stderr.toString())) {
        throw new Error(result.stderr.toString().trim() || "Cannot unprotect the GitLab fork's default branch.");
      }
    }

    // Same push mirror as fj-to-github, authorized by a writable GitLab deploy key.
    const mirrorsPath = `repos/${forgejoFork.full_name}/push_mirrors`;
    let pushMirror: PushMirror | null | undefined;
    for (let page = 1; ; page++) {
      const batch = await api<PushMirror[]>(`${mirrorsPath}?limit=50&page=${page}`);
      pushMirror = batch?.find(item => item.remote_address.toLowerCase() === gitlabFork.ssh_url_to_repo.toLowerCase());
      if (pushMirror || !batch?.length) break;
    }
    pushMirror ??= await api<PushMirror>(mirrorsPath, false, "POST", {
      remote_address: gitlabFork.ssh_url_to_repo,
      use_ssh: true,
      interval: "8h",
      sync_on_commit: true,
    });
    const publicKey = pushMirror?.public_key?.trim();
    if (!publicKey) {
      throw new Error(`The push mirror to ${gitlabForkUrl} has no generated SSH key. Remove that push target and rerun.`);
    }
    const keyMaterial = (key: string) => key.trim().split(/\s+/).slice(0, 2).join(" ");
    // shortcut: reads one page of 100 deploy keys (glab --paginate prints one array per page), paginate if a fork ever has more.
    const deployKeys: { key: string; can_push: boolean }[] = await glab(`projects/${gitlabFork.id}/deploy_keys?per_page=100`).json();
    const existingKey = deployKeys.find(key => keyMaterial(key.key) === keyMaterial(publicKey));
    if (existingKey?.can_push === false) {
      throw new Error("The mirror's GitLab deploy key is read-only. Grant it write access and rerun.");
    }
    if (!existingKey) {
      await glab("--method", "POST", `projects/${gitlabFork.id}/deploy_keys`,
        "-f", `title=Forgejo push mirror: ${host}/${forgejoFork.full_name}`, "-f", `key=${publicKey}`, "-F", "can_push=true");
    }
    // Sync only after GitLab accepts the key. This endpoint queues the push.
    await api(`${mirrorsPath}-sync`, false, "POST");
    console.log(`Fork square ready: work in https://${host}/${forgejoFork.full_name}; contribute from ${gitlabForkUrl}.`);
    return;
  }

  // Search owned forks by network identity, rather than assuming the fork
  // kept upstream's name. REST list results omit parent/source information.
  const pages: Repository[][] = await $`gh api --hostname github.com --method GET user/repos -f affiliation=owner -f per_page=100 --paginate --slurp`.quiet().json();
  const networkId = original.source?.id ?? original.id;
  let githubFork: Repository | undefined;
  for (const candidate of pages.flat().filter(repo => repo.fork)) {
    const details: Repository = await $`gh api --hostname github.com repos/${candidate.full_name}`.quiet().json();
    if ((details.source?.id ?? details.parent?.id) === networkId) {
      githubFork = details;
      break;
    }
  }
  if (!githubFork) {
    githubFork = await $`gh api --hostname github.com --method POST repos/${original.full_name}/forks -F default_branch_only=true`.quiet().json();
  }
  if (!githubFork?.full_name) throw new Error("GitHub did not return the fork's repository name.");

  // Fork creation is asynchronous. Wait for the repository API to see it
  // before invoking fj-to-github, which would otherwise try to create it.
  for (let attempt = 0; ; attempt++) {
    const result = await $`gh api --hostname github.com repos/${githubFork.full_name}`.quiet().nothrow();
    if (result.exitCode === 0) break;
    if (!/\(HTTP 404\)/.test(result.stderr.toString())) {
      throw new Error(result.stderr.toString().trim() || "Cannot access the GitHub fork.");
    }
    if (attempt >= 59) throw new Error("GitHub fork did not become available within five minutes. Rerun to resume.");
    await Bun.sleep(5000);
  }

  await $`fj-to-github ${`${host}/${forgejoFork.full_name}`} ${githubFork.full_name}`;
  console.log(`Fork square ready: work in https://${host}/${forgejoFork.full_name}; contribute from https://github.com/${githubFork.full_name}.`);
}

try {
  await main();
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
}
