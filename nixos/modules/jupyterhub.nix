# On-demand personal JupyterHub service for quick Python and Bun/JS scripts.
{
  config,
  lib,
  pkgs,
  ...
}: let
  alias = "jup";
  port = 18888;
  hubPort = 18889;
  proxyApiPort = 18890;
  user = "lotus";
  homeDirectory = config.users.users.${user}.home;
  stateDir = "${homeDirectory}/.local/state/jupyterhub";
  tailnetCfg = config.services.lferrazTailnetAccess;
  publicHost = "${alias}.${tailnetCfg.baseHost}";
  publicHostRegex = lib.escapeRegex publicHost;

  jupyterEnv = pkgs.python3.withPackages (p:
    with p; [
      duckdb
      ipykernel
      jupyterhub
      jupyterlab
    ]);

  duckdbNodeModules = let
    version = "1.5.6-r.2";
    nodeApi = pkgs.fetchurl {
      url = "https://registry.npmjs.org/@duckdb/node-api/-/node-api-${version}.tgz";
      hash = "sha512-xDXSabc44PIe7xzTVYtfXKkp1eqvXJSOPoYfgtcdj5ThYiy1lyNI1AGx8NHIg134pwy2xW4iqQ5IvKXVD/OKPg==";
    };
    nodeBindings = pkgs.fetchurl {
      url = "https://registry.npmjs.org/@duckdb/node-bindings/-/node-bindings-${version}.tgz";
      hash = "sha512-VthQ+73BXaxJCAcMEb5/tsArNaDcQ1DusAzlh7F6VXgoWRnK3F/j5+IQaHnlbSVNuYH5aGDZZIpAUQZvJrshlA==";
    };
    nodeBindingsLinuxX64 = pkgs.fetchurl {
      url = "https://registry.npmjs.org/@duckdb/node-bindings-linux-x64/-/node-bindings-linux-x64-${version}.tgz";
      hash = "sha512-Vrr5W9xrQB6Xnv4mgFuyzbvjKBrjMCQdAQiIWzcDOuKW+HpJKhjSUuNnOXplFmryy2eTsP/t7fodiqrgDPJYRA==";
    };
    detectLibc = pkgs.fetchurl {
      url = "https://registry.npmjs.org/detect-libc/-/detect-libc-2.1.2.tgz";
      hash = "sha512-Btj2BOOO83o3WyH59e8MgXsxEQVcarkUOpEYrubB0urwnN10yQ364rsiByU11nZlqWYZm05i/of7io4mzihBtQ==";
    };
  in
    pkgs.stdenv.mkDerivation {
      pname = "duckdb-node-api";
      inherit version;
      dontUnpack = true;
      nativeBuildInputs = [pkgs.autoPatchelfHook];
      buildInputs = [pkgs.stdenv.cc.cc.lib];
      installPhase = ''
        runHook preInstall
        mkdir -p \
          $out/node_modules/@duckdb/node-api \
          $out/node_modules/@duckdb/node-bindings \
          $out/node_modules/@duckdb/node-bindings-linux-x64 \
          $out/node_modules/detect-libc
        tar -xzf ${nodeApi} --strip-components=1 -C $out/node_modules/@duckdb/node-api
        tar -xzf ${nodeBindings} --strip-components=1 -C $out/node_modules/@duckdb/node-bindings
        tar -xzf ${nodeBindingsLinuxX64} --strip-components=1 -C $out/node_modules/@duckdb/node-bindings-linux-x64
        tar -xzf ${detectLibc} --strip-components=1 -C $out/node_modules/detect-libc
        runHook postInstall
      '';
    };

  kernels = pkgs.jupyter-kernel.create {
    definitions = {
      python3 = {
        displayName = "Python 3";
        argv = [
          jupyterEnv.interpreter
          "-m"
          "ipykernel_launcher"
          "-f"
          "{connection_file}"
        ];
        language = "python";
        logo32 = "${jupyterEnv}/${jupyterEnv.sitePackages}/ipykernel/resources/logo-32x32.png";
        logo64 = "${jupyterEnv}/${jupyterEnv.sitePackages}/ipykernel/resources/logo-64x64.png";
      };
      bun = {
        displayName = "Bun (JavaScript / TypeScript)";
        argv = [
          "${lib.getExe pkgs.cdp-kernel}"
          "kernel"
          "--runtime"
          "bun"
          "--conn"
          "{connection_file}"
        ];
        language = "typescript";
        interruptMode = "message";
        env = {
          NODE_PATH = "${duckdbNodeModules}/node_modules";
        };
        logo32 = null;
        logo64 = null;
        metadata = {
          runtime = "bun";
          debugger = false;
        };
      };
    };
  };

  waitForReady = pkgs.writeShellApplication {
    name = "jupyterhub-wait-ready";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      gawk
      gnugrep
      iproute2
    ];
    text = ''
      pid_file="''${RUNTIME_DIRECTORY:?RUNTIME_DIRECTORY must be set}/jupyterhub-proxy.pid"
      deadline=$((SECONDS + 15))
      while [ "$SECONDS" -lt "$deadline" ]; do
        if [ -n "''${MAINPID:-}" ] && ! kill -0 "$MAINPID" 2>/dev/null; then
          echo "JupyterHub process ($MAINPID) exited before becoming ready" >&2
          exit 1
        fi
        proxy_pid=""
        if [ -r "$pid_file" ]; then
          proxy_pid=$(tr -dc '0-9' <"$pid_file" || true)
        fi
        if [ -n "$proxy_pid" ] \
          && { [ -z "''${MAINPID:-}" ] || [ "$(awk '/^PPid:/ {print $2}' "/proc/$proxy_pid/status" 2>/dev/null || true)" = "$MAINPID" ]; } \
          && ss -Htlpn "src = 127.0.0.1 and sport = :${toString port}" 2>/dev/null | grep -Fq "pid=$proxy_pid," \
          && curl --silent --fail --max-time 2 http://127.0.0.1:${toString port}/hub/health >/dev/null 2>&1; then
          exit 0
        fi
        sleep 0.1
      done
      echo "Timed out waiting for JupyterHub proxy route on 127.0.0.1:${toString port}/hub/health" >&2
      exit 1
    '';
  };

  jupyterhubConfig = pkgs.writeText "jupyterhub_config.py" ''
    import os
    from jupyterhub.auth import Authenticator
    from jupyterhub.spawner import SimpleLocalProcessSpawner


    class SingleUserAutoAuthenticator(Authenticator):
        auto_login = True

        async def authenticate(self, handler, data=None):
            return "${user}"


    class ZshLocalProcessSpawner(SimpleLocalProcessSpawner):
        def user_env(self, env):
            env = super().user_env(env)
            env["SHELL"] = "${pkgs.zsh}/bin/zsh"
            return env


    c.JupyterHub.bind_url = "http://127.0.0.1:${toString port}"
    c.JupyterHub.hub_ip = "127.0.0.1"
    c.JupyterHub.hub_port = ${toString hubPort}
    c.ConfigurableHTTPProxy.api_url = "http://127.0.0.1:${toString proxyApiPort}"
    # Preserve Caddy's X-Forwarded-Proto and X-Forwarded-Host instead of appending
    # loopback HTTP hop values.
    c.ConfigurableHTTPProxy.command = [
        "${lib.getExe pkgs.configurable-http-proxy}",
        "--no-x-forward",
    ]
    c.ConfigurableHTTPProxy.pid_file = os.path.join(
        os.environ.get("RUNTIME_DIRECTORY", "."),
        "jupyterhub-proxy.pid",
    )

    # Caddy -> lferraz-tailnet-on-demand forwards requests over loopback while
    # preserving the Tailnet hostname in X-Forwarded-Host.
    c.JupyterHub.forwarded_host_header = "X-Forwarded-Host"
    c.JupyterHub.trusted_downstream_ips = ["127.0.0.1", "::1"]
    c.JupyterHub.cleanup_servers = True
    c.JupyterHub.cleanup_proxy = True

    # Private Tailnet access is the sole boundary (with cors = false blocking
    # cross-origin browser reads); sign directly into lotus's personal server.
    c.JupyterHub.authenticator_class = SingleUserAutoAuthenticator
    c.Authenticator.allowed_users = {"${user}"}
    c.Authenticator.admin_users = {"${user}"}

    c.JupyterHub.spawner_class = ZshLocalProcessSpawner
    c.ZshLocalProcessSpawner.home_dir_template = "${homeDirectory}"
    c.Spawner.default_url = "/lab"
    c.Spawner.notebook_dir = "${homeDirectory}"
    c.Spawner.cmd = ["${jupyterEnv}/bin/jupyterhub-singleuser"]
    c.Spawner.args = [
        "--ServerApp.allow_origin_pat=^https?://${publicHostRegex}(?::[0-9]+)?$",
        "--ServerApp.trust_xheaders=True",
        "--MappingKernelManager.cull_idle_timeout=0",
    ]
    c.Spawner.environment = {
        "JUPYTER_PATH": "${kernels}",
    }
    c.Spawner.env_keep = [
        "PATH",
        "PYTHONPATH",
        "CONDA_ROOT",
        "CONDA_DEFAULT_ENV",
        "VIRTUAL_ENV",
        "LANG",
        "LC_ALL",
        "JUPYTERHUB_SINGLEUSER_APP",
        "SSL_CERT_FILE",
        "NIX_SSL_CERT_FILE",
        "BUN_OPTIONS",
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_CACHE_HOME",
        "XDG_STATE_HOME",
        "SSH_AUTH_SOCK",
    ]
  '';
in {
  systemd.user.services.jupyterhub = {
    description = "JupyterHub personal notebook service";
    # Started on demand by lferraz-tailnet-on-demand; do not activate at login.
    wantedBy = [];
    unitConfig.ConditionUser = user;

    environment = {
      HOME = homeDirectory;
      JUPYTER_PATH = "${kernels}";
    };
    path = [
      "/etc/profiles/per-user/${user}"
      "${homeDirectory}/.nix-profile"
      "/run/current-system/sw"
    ];

    serviceConfig = {
      ExecStart = "${jupyterEnv}/bin/jupyterhub --config ${jupyterhubConfig}";
      # Wait until configurable-http-proxy has registered the Hub default route
      # before systemctl start returns to lferraz-tailnet-on-demand.
      ExecStartPost = lib.getExe waitForReady;
      TimeoutStartSec = 20;
      WorkingDirectory = "%S/jupyterhub";
      StateDirectory = "jupyterhub";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "jupyterhub";
      RuntimeDirectoryMode = "0700";
      Restart = "no";
      UMask = "0077";
    };
  };

  services.lferrazTailnetAccess.proxy.aliases.${alias} = {
    inherit port;
    service = "jupyterhub.service";
    inherit user;
    # Authenticated Hub routes must stay same-origin only; omit Caddy's reflected CORS headers.
    cors = false;
    # No idleTimeout: once started on demand, stays running until stopped manually.
    startupTimeout = 60;
  };

  services.machineBackups.directories = [
    {
      name = "jupyterhub";
      kind = "sqlite";
      paths = [stateDir];
      scopes = ["home" "services"];
      optional = true;
      # Keep running notebooks undisturbed during backups; SQLite uses online exports.
      writerCoverageNote = "JupyterHub's SQLite state database uses consistent online exports while the server remains running; cookie secret is read live.";
    }
  ];
}
