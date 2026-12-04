# homeserver

Ansible playbook that provisions a single homelab box (target shape: i5-8600,
64 GB DDR4, NVMe) with an all-Docker service stack. Everything is idempotent —
re-running is safe.

## What it installs

| Service       | Port (LAN)  | Notes                                                        |
|---------------|-------------|-------------------------------------------------------------|
| Pi-hole       | 53, 67/udp, 8082 | DNS sinkhole + ad blocking + **DHCP for the LAN** (host networking). |
| Paperless-ngx | 8000        | Document management. Auto-imports from the Samba `consume` folder. |
| Outline       | 3000        | Team wiki. First login = admin; set up a login provider.    |
| Authentik     | 9000        | IdP / SSO (OIDC). First-run: `/if/flow/initial-setup/`.     |
| Hermes Agent  | 8642        | Agent + gateway. OpenAI-compatible API server on 8642 (its web dashboard is not used). |
| Arcane        | 3552        | Docker management UI (Portainer alternative). First run: log in as `arcane`, password from `data/initial-admin-password` in its volume (see the container log). |
| Stirling PDF  | 8081        | PDF toolkit (merge/split/OCR/convert). Login is ON: **admin/stirling** — change it. |
| llama.cpp     | 8085        | Local LLM on the RTX 3050 6GB + RAM: Qwen4-35B-A3B, 64k context, OpenAI-compatible API + chat UI. See *Local LLM*. |
| SearXNG       | —           | Private metasearch (Google/Bing/DDG/… queried by the box, no API keys). UI on `search`. |
| MCP: web search | —         | `mcp-searxng`: search + page reader (URL → Markdown) for agents. See *Web search & browsing for agents*. |
| MCP: browser  | —           | Playwright MCP: headless Chromium agents can drive. Bearer-token gated. |
| Windmill      | 8001        | Workflow engine / script runner (server + workers + own Postgres). Login: **admin@windmill.dev/changeme** — change it. |
| nginx         | 80          | Reverse proxy: one subdomain per service (see below).                       |
| Samba         | 445         | File share `homelab` (contains the Paperless `consume` drop folder). Reached by name, not via nginx. |

All app data lives under `/opt/homelab/` (tunable in `deploy/group_vars/all.yml`). A daily
restic job (cron 02:30) backs it up to the CIFS share on `gin` — see the Backups section below.

## Reverse proxy & subdomains (nginx + Pi-hole)

The box is `koriander15` at `192.168.178.55`. Everything is reachable by
subdomain; **the box is the LAN's DHCP server** (Pi-hole), and the DHCP server
hands itself out as the clients' DNS server — no per-device DNS configuration
needed. The private zone defaults to `.lan` (configurable via `rp_domain`; do
**not** use `.local` — it's reserved for mDNS).

DHCP specifics (`pihole_dhcp_*` in `group_vars`): pool `192.168.178.100-200`, the
FRITZ!Box stays the gateway (`pihole_dhcp_router`), leases are 24 h. The box's own
address (`rp_box_ip`) must be **static on the host** (netplan: `dhcp4: false`,
`addresses: [192.168.178.55/24]`, default route via the gateway) — a DHCP server
cannot hand out its own address (`not using configured address ... in use by the
server or relay`), and this address would otherwise change on the next renew while
every DNS record points at it. Pi-hole's container runs with
`network_mode: host` because a bridged container cannot serve DHCP (the Pi-hole
docs' alternative is a DHCP relay); that is also why the `dns` subdomain is
proxied to `<box>:8082` instead of a compose service name. The playbook **asserts** this address: if the
box comes up anywhere else it stops in `pre_tasks` (before touching anything)
and prints the netplan stanza to fix, rather than provisioning a stack whose
records all point into the void.

| Subdomain (`koriander15.lan`) | Service | How it's reached |
|-------------------------------|---------|------------------|
| *(apex)* `koriander15.lan`    | entry page | service cards with links + **live container status** (Arcane API), mobile layout, System/Light/Dark toggle |
| `doc`                         | Paperless-ngx | nginx → `paperless:8000` |
| `auth`                        | Authentik   | nginx → `authentik:9000` |
| `agent`                       | Hermes Agent API | nginx → `hermes:8642` (OpenAI-compatible, Bearer `hermes_api_key`, SSE unbuffered) |
| `kb`                          | Outline     | nginx → `outline:3000` |
| `pdf`                         | Stirling PDF | nginx → `stirling:8080` |
| `automation`                  | Windmill    | nginx → `windmill-server:8000` (UI + API; generous timeouts, no LSP sidecar) |
| `dns`                         | Pi-hole     | nginx → `192.168.178.55:8082` (host networking, no compose name) |
| `container`                   | Arcane      | nginx → `arcane:3552` |
| `search`                      | SearXNG     | nginx → `searxng:8080` |
| `mcp-search`                  | mcp-searxng | nginx → `mcp-searxng:3000` (`/mcp`, **Bearer `mcp_auth_token`** checked by nginx and the server) |
| `mcp-browser`                 | Playwright MCP | nginx → `playwright:8931` (`/mcp`, **Bearer `mcp_auth_token`**; own `browser` network) |
| `llm`                         | llama.cpp   | nginx → `llm:8080` (OpenAI-compatible `/v1` + chat UI, SSE unbuffered, 30 min timeouts) |
| `share`                       | **Samba**   | **not proxied** — resolves straight to the box; connect `\\share.koriander15.lan\homelab` |

How it fits together:

- **Pi-hole** hosts all the names as v6 static records (`pihole.toml [dns] hosts`,
  set by the playbook via `FTLCONF_dns_hosts`): every
  `<sub>.koriander15.lan` → `192.168.178.55`. The Pi-hole admin password is
  set from `group_vars` (`FTLCONF_webserver_api_password`, Pi-hole v6).
  `rp_router_dns_names` adds records that point at the *router* instead:
  `fritz.box` → `192.168.178.1`. The whole `.fritz.box` zone is additionally
  forwarded to the router (`FTLCONF_misc_dnsmasq_lines`), because it is a real
  public domain and its AAAA would otherwise be answered by the upstream
  resolvers instead of by the FRITZ!Box.
- **nginx** dispatches by `Host` header to the right container. Each upstream
  is resolved at *request* time via the Docker built-in DNS (`resolver
  127.0.0.11` + a variable in `proxy_pass`), so nginx starts cleanly even if an
  upstream isn't up yet, and recovers automatically when a container restarts.
- **App URLs** (Paperless `PAPERLESS_URL`, Outline `URL`, Authentik
  `AUTHENTIK_HOST`, Arcane `ARCANE_APP_URL`) are set to their subdomains, since they
  embed links / OAuth redirects / magic-link emails.
- The direct ports (e.g. `:8080`, `:3552`) keep working too; the subdomains are
  the intended LAN entry point. For HTTPS later, put a TLS-terminating proxy in
  front or add certificates — not covered here.
- **HTTP only, so no app may force https.** Nothing listens on 443 and the proxy
  speaks plain HTTP. Outline's `FORCE_HTTPS` defaults to **true**, which made
  the wiki answer every request with `301 -> https://kb.<box>.<domain>/` — a dead
  end that looks exactly like a broken service (and the redirect is cached by the
  browser as permanent). `docker-compose.yml.j2` therefore pins
  `FORCE_HTTPS: "false"` for that service; drop the line again when a
  TLS-terminating proxy is put in front, or the 301 leads back to a closed port.

Tuning: edit `rp_subdomains` / `rp_labels` / `rp_services` in `group_vars` to add
or rename subdomains; `rp_domain`, `rp_box_name`, `rp_box_ip`, `rp_http_port` set
the zone and box identity. `rp_services` holds the per-card `icon` and the compose
`service` whose container the entry page checks for health (see below).

## Entry page (apex index)

`http://koriander15.lan` is the LAN entry point: one card per subdomain (plus the
Samba share), each card linking to its service and showing that service's **live
Docker health**. It is one self-contained HTML file
(`templates/nginx-index.html.j2` → `/opt/homelab/nginx/index.html`; no CDN, no
external requests), and it is built for phones as much as for a desktop: one card
per row below 640 px, the whole card is the tap target, every card carries a
`copy` button for its link (the Samba card copies the `\\share…\homelab` UNC
path instead), and a header button cycles the theme **System → Light → Dark**.
System is the default and follows the OS setting; the choice is stored per
browser.

The status chips mean: `healthy` (green) — Docker healthcheck passing,
`running` (blue) — container up, **no healthcheck defined**, `starting` /
`paused` / `created` (amber), `unhealthy` / `restarting` / `stopped` (red), and
`not deployed` when Arcane knows no container for that compose service. The pill
in the header counts the running ones (`10 / 10 up`). The list refreshes every
30 s, when the tab becomes visible again, and on the Refresh button.

Where the status comes from, and why the API key never reaches the browser:

- Source is Arcane's API — `GET /api/environments/0/containers`, environment `0`
  being Arcane's built-in "Local Docker" environment on this box.
- `arcane_api_key` (in `group_vars`) is injected by **nginx**, not by the page:
  the apex vhost gets exactly one proxy location, `GET /api/containers`, whose
  upstream URI is hard-coded in `templates/nginx.conf.j2`. The page fetches that
  same-origin path, so there is no CORS preflight, no key in the page source and
  no way for the page (or anyone editing it) to call another endpoint — every
  other Arcane path answers `404` through the proxy and every non-GET method
  `403`.
- That key is the same credential the Arcane UI issues and refills
  (Environments → Local Docker → API keys) and it can control the Docker daemon,
  so it only ever travels in the `X-API-Key` request header server-side, and the
  rendered `nginx.conf` is `0640 root:root` for exactly that reason (it is the
  only file in `/opt/homelab/nginx/` that is not world-readable).
- Rotating it: Arcane UI → regenerate the key → update `arcane_api_key` in
  `group_vars` → re-apply just the proxy and the page:
  `ansible-playbook -i inventory sites/homeserver.yml --tags proxy`
- `arcane_api_key: ""` renders no location at all (nothing exposed) and the
  cards then show `status unavailable` / `unknown` — the page degrades to a plain,
  still-working link list. Same if Arcane is down: the chips say `unknown` and
  the header pill says `status unavailable`.

## DNS: IPv6 clients and the FRITZ!Box

Pi-hole hands its own address to clients over **DHCPv4**, but the IPv6 side stays
the FRITZ!Box's job: it announces itself as DNS server via router advertisement /
DHCPv6. Windows lists that IPv6 server **first**, and an NXDOMAIN is a final
answer (only a timeout makes it try the next server), so the router decides and
Pi-hole never gets asked. It looks like a broken Pi-hole:

```
nslookup koriander15.lan                 -> Server: fritz.box  fd00::7eff:4dff:fe9e:183a
                                            Non-existent domain
nslookup koriander15.lan 192.168.178.55  -> 192.168.178.55   (Pi-hole, over IPv4)
nslookup koriander15.lan <box-ipv6>      -> 192.168.178.55   (Pi-hole, over IPv6)
```

The failure is also name-specific: the FRITZ!Box forwards the *subdomains* to
Pi-hole (`doc.koriander15.lan` answers) but keeps the apex for itself — the one
name it already knows from its own device list (`koriander15.fritz.box`) — and
answers NXDOMAIN. And only for queries that carry nothing beyond RD, which is
what Windows' resolver and `nslookup` send; the same query with the AD bit set
(`dig`'s default) or with an EDNS OPT record comes back with the forwarded
answer. Pi-hole is not at fault either way: it answers the apex over IPv4 **and**
over IPv6 and listens on `[::]:53`.

Fix — hand clients Pi-hole as DNSv6 (Pi-hole's FRITZ!Box guide, "Pi-hole als DNS
Server via IPv6"):

1. `Heimnetz > Netzwerk > Netzwerkeinstellungen > IP-Adressen >
   IPv6-Konfiguration > Unique Local Addresses`: *"ULA immer zuweisen"* (pick
   your own prefix), then reconnect the box's WiFi — it gets a stable ULA IPv6
   (`ip address | grep "inet6 fd"`). The global address it has today is SLAAC and
   follows the ISP prefix, so the ULA is the right target.
2. Same page, `DNSv6-Server im Heimnetz` = that address, and tick *"DNSv6-Server
   auch über Router Advertisement bekanntgeben (RFC 5006)"*.

Afterwards clients ask Pi-hole for A and AAAA and every name in the zone
resolves. FRITZ!OS 8.20 note: the field can refuse the address unless all four
segments are filled (put 0 where you have none). Without touching the router, the
stopgap is a pinned DNS address (`192.168.178.55`) on the client.

One consequence for the proxy: Pi-hole publishes an AAAA for its own hostname,
which *is* the apex record, so **nginx listens on IPv4 and IPv6** (`0.0.0.0:80` +
`[::]:80` in the compose file, `listen [::]:80` in every server block). An
IPv4-only proxy refuses that AAAA and IPv6-preferring clients stall on it before
falling back to the A record.

## Chrome upgrades to HTTPS — this stack is plain HTTP

Chrome's *Immer sichere Verbindungen verwenden* (Settings > Privacy and security
> Security, "Always") rewrites a typed name to `https://` and does **not** fall
back when the connection is refused. Nothing here listens on 443, so every
service name looks dead in exactly that one browser — Edge's default
("Automatic") falls back to `http://` and works, as do curl and PowerShell.

The triage that identifies this cause (in this order):

```
on the box:   curl -H 'Host: kb.koriander15.lan' http://127.0.0.1/   -> 200
from a client: curl https://kb.koriander15.lan/                      -> refused
nginx log:    no request for that name at all (also no 4xx/5xx)
```

That last line is the tell: the request never leaves the browser. `docker ps`,
`ss -lntp` and the nginx config are all clean — the fault is client-side, and no
amount of proxy/DNS work changes it. Fix it on the client: set that setting to
"Balanced", or clear a cached pin under `chrome://net-internals/#hsts` >
*Delete domain security policies*.

The alternative is real TLS (a local CA, cert on 443, `https://` in
`paperless_url` / `outline_app_url` / `windmill_base_url`, `FORCE_HTTPS: "true"`
back on for Outline) — an all-or-nothing change. Those three URLs are baked into
OIDC redirect URIs, so a half-TLS stack breaks logins instead of fixing them.

## Paperless: documents in through the Samba share

`\\share.koriander15.lan\homelab` (user `tom`, password `samba_password`) is
`/opt/homelab/samba` on the box. Anything dropped into its `consume\` subfolder
is imported by Paperless within seconds: the compose file bind-mounts that host
directory onto Paperless' own `CONSUMPTION_DIR` (`/usr/src/paperless/consume`),
which the Samba container and the paperless container share, so the image's
inotify watcher fires on the SMB write itself — no polling interval needed.
Keep `consume\` flat; Paperless does recurse into subfolders, but a subfolder
has to be empty below its last file.

Mounting at the image's default paths is deliberate: `DATA_DIR`
(`/usr/src/paperless/data`, the database/index) and `MEDIA_ROOT`
(`/usr/src/paperless/media`, originals + thumbnails) are bind-mounted the same
way. All three trees then live under `/opt/homelab` and are inside the restic
snapshot, and there is no `PAPERLESS_*_DIR` path variable left to misspell.
The former `PAPERLESS_CONSUME_DIR` / `PAPERLESS_DATADIR` were read by no code
path in the image (`settings.py` reads `PAPERLESS_CONSUMPTION_DIR`,
`PAPERLESS_DATA_DIR`, `PAPERLESS_MEDIA_ROOT`), so Paperless silently kept the
anonymous volumes the image declares for those paths: files dropped into the
share were never consumed, and database and documents sat outside the backup.

The database is PostgreSQL (`paperless-db`), not the image's SQLite fallback:
the engine follows the presence of `PAPERLESS_DBHOST` (see
`src/paperless/settings/custom.py`) and the password variable is
`PAPERLESS_DBPASS`. The share root and `consume` are `0777` because the Samba
container writes as root while Paperless runs as uid 1000; the image's
`init-folders` service chowns the three trees to `paperless:paperless` on every
start, so the host directories need to exist but must not be pre-chowned.

## Backups (restic -> the CIFS share on `gin`)

A cron job snapshots the homelab data every day at 02:30 into a restic
repository on `//gin/Public/koriander15-backup`:

```
/opt/homelab-backup/restic-backup.sh     # the job (cron, root; log /var/log/homelab-backup.log)
/opt/homelab-backup/restic-restore.sh    # restore (see below)
/opt/homelab-backup/.restic-env          # 0600: repository, password, paths, retention
/opt/homelab-backup/.cifs-credentials    # 0600: SMB credentials for the mount
```

What goes in (`restic_paths`): `/opt/homelab` (all service state), `/etc/netplan`
and Arcane's volume `compose_arcane-data` (docker names it
`<compose_project>_<volume>`, and the project name is pinned to the box's
`compose` — see *The compose project name* below). `/opt/homelab` covers Paperless
completely now that its service mounts at the image's own paths:
`/opt/homelab/paperless/db` (the PostgreSQL cluster),
`/opt/homelab/paperless/{data,media}` (search index, logs, originals and
thumbnails) and `/opt/homelab/samba/consume` (the drop folder). Before the file
backup the job dumps every running PostgreSQL container (`pg_dumpall`, user read
from the container's `POSTGRES_USER`) — `homelab-paperless-db` included, because
the dump walks `docker ps` by image name — includes the dumps in the same snapshot
and deletes the local copies afterwards — a hot copy of a running cluster is not a
usable backup, the dumps are. No postgres container running means no dumps, not an
error. Retention follows the other restic jobs in this environment: **30 daily,
8 weekly, 12 monthly**, pruned on every run.

The share is mounted root-only from `/etc/fstab`
(`credentials=…,uid=0,gid=0,file_mode=0600,dir_mode=0700,_netdev,nofail`) and
both scripts re-check `mountpoint -q /mnt/gin` and abort when the share is not
mounted — otherwise restic would quietly fill up a directory on the local disk
that merely looks like the backup share. The repository is readable by root
only. First snapshot on this box: 655 MiB / 8030 files in ~18 s, 52 MiB in the
repository (deduplicated + compressed).

Restoring:

```
/opt/homelab-backup/restic-restore.sh --list          # what is in the repository
/opt/homelab-backup/restic-restore.sh                 # latest snapshot into
                                                      #   /var/tmp/homelab-restore (nothing live is touched)
/opt/homelab-backup/restic-restore.sh <snapshot-id>   # a specific one, same behaviour
/opt/homelab-backup/restic-restore.sh --in-place --yes
                                                      # DESTRUCTIVE: docker compose down,
                                                      #   restore over the live paths, stack back up
```

Without `--yes` the in-place mode refuses to run. The PostgreSQL dumps of the
restored snapshot then sit in `/var/tmp/homelab-db-dumps`; replay one with

```
zcat /var/tmp/homelab-db-dumps/homelab-paperless-db.sql.gz | docker exec -i homelab-paperless-db psql -U paperless -d postgres
```

because the file restore only brings the clusters back as far as the hot copy
went. The staging mode is the safe way in: restore, look, copy back what you
need.

Two things not to lose: `restic_password` in `group_vars` (without it the
snapshots on the share are unreadable — generated with `openssl rand -hex 32`),
and the SMB account, which is literally `gin\tom`: the backslash is part of the
name, `mount.cifs` rejects the split `domain=`/`username=` form. An Uptime Kuma
push monitor is optional (`restic_uptime_kuma_url`, off by default).



`.fritz.box` deserves its own note: it is a registered public domain, so a client
that asks Pi-hole gets whichever internet host answers it — with the current
upstreams (Google DNS) that was `212.42.244.122` for A and `2001:bf0:244:244::122`
for AAAA. The playbook therefore pins `fritz.box` → `192.168.178.1`
(`rp_router_dns_names`) and forwards the rest of `.fritz.box` to the router, so
the router UI is reachable by name and nothing in that zone leaves the LAN.

## Using the agent from other machines

One `hermes` container runs `hermes gateway run`, which serves two surfaces:

- **OpenAI-compatible API** — `http://agent.<box>.<domain>/v1`, ready to use:
  Bearer token = `hermes_api_key` (must be at least 16 characters, otherwise the
  gateway refuses to start the server and says so in its log), model name
  `hermes-agent`. Works with Open WebUI, LobeChat, ChatBox, plain `curl`, …
  nginx disables buffering for this subdomain, so SSE streaming stays live
  (`ttfb` well under a second even on long agent turns).
- **Messaging bots** (Telegram, Discord, Slack, Matrix, …) — needs a bot token
  from the provider: `docker exec -it homelab-hermes hermes gateway setup`, then
  restart the container. The gateway **denies unknown senders** unless they are
  allowlisted (`TELEGRAM_ALLOWED_USERS=<your-id>`) or you opt into open policies.

Security: whoever holds `hermes_api_key` can drive the agent, and the terminal
backend inside the container is `local` (the gateway logs a warning about exactly
that). Keep the port LAN-only — it is bound to `127.0.0.1` and only reachable
through nginx. A sandboxed backend (`terminal.backend: docker`) is the next step.

## Local LLM (llama.cpp)

Local models for the LAN, served by `llama-server` (image
`ghcr.io/ggml-org/llama.cpp:server-cuda`) as the `llm` service, in **router
mode**: one server offers every model in `llm_models` and loads the one a request
names (the `model` field). Only one model is loaded at a time (`llm_models_max`).
A request for the other model unloads the current one first, which takes roughly
10–30 s. So if two clients use different models at the same time, they keep
pushing each other out. Requests without `model` are rejected with 400.

- **Model** (`llm_models`, rendered to the presets in `templates/llm-models.ini.j2`):
  `qwen4-35b-a3b` (loaded at startup):
  [Qwen4-35B-A3B](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF),
  Unsloth's `UD-Q4_K_XL` quant (36.2 GB in two files, Apache-2.0). It is a
  Mixture-of-Experts model: 35B parameters in total, ~3B active per token, plus
  a 20B n-gram embedding table (the second file, 11.5 GB) that is only looked
  up, never computed on, so it stays in RAM. Only every 4th layer keeps a full
  KV cache, which keeps 64k of context small. Sampling defaults follow the
  model card (temperature 1.0, top-p 0.95, top-k 20); thinking depth is set
  per request with `reasoning_effort` (`off`, `low`, `high`, `xhigh`). It needs
  a llama.cpp build with Qwen4 support (`qwen4exp`), so pull the image when
  deploying it.

  It uses **64k context** (`ctx_size`). The MoE design is what makes it fit a
  **6 GB** card: attention, shared weights and the KV cache sit on the GPU, the
  routed experts in system RAM. The cache is q8_0. More models can be added to
  `llm_models`; the router then swaps between them on demand.
- **GPU/RAM split:** llama.cpp's `--fit` (on by default) picks how many expert
  layers move to RAM so the rest fills the free VRAM, leaving `fit_target_mib`
  free. Pin it per model with `n_cpu_moe` once you have benchmarked it
  (`docker exec homelab-llm llama-bench …`); lower = more on the GPU = faster.
- **Memory:** the loaded model's weights (~36 GB of RAM with `llm_load_mode:
  none`, n-gram table included) on top of the ~6 GB the rest of the stack uses;
  unloading the model frees them. Measured on this box: ~20 tokens/s
  generation, ~350 tokens/s prefill, 5.6 GB VRAM. Prefilling a full 64k prompt
  still takes minutes,
  hence nginx's 30-minute timeouts on this subdomain.
- **First use:** a model's weights are downloaded from Hugging Face into
  `llm_models_dir` (`/opt/homelab/llm/models`) on its first load — for the
  startup model on the first container start. The directory (~36 GB) is
  excluded from the restic backup because it is re-downloadable. Removing a
  model from `llm_models` does not delete its weights; remove its
  `models--<org>--<repo>` directory there by hand.
- **Use it:** chat UI at `http://llm.<box>.<domain>` (pick the model in its
  model selector), API base URL `http://llm.<box>.<domain>/v1`, model
  `qwen4-35b-a3b`; `GET /models` shows whether it is loaded. Keyless unless
  `llm_api_key` is set in `secrets.yml`. To make it Hermes' model, set
  `hermes_model_base_url: "http://llm:8080/v1"` and `hermes_model_name` to its
  name.
- **Adding a model:** append an entry to `llm_models` and re-run the playbook
  (the container restarts to read the new presets).
- **Text only:** `--no-mmproj` keeps the vision projector (~0.9 GB) off the
  6 GB card. Drop that line in the compose template for image input.

**Driver.** The playbook installs Ubuntu's prebuilt, Canonical-signed modules
(`linux-modules-nvidia-<branch>-generic` + `nvidia-headless-no-dkms-<branch>`,
branch `nvidia_driver_branch`) — they load with **Secure Boot on**, no DKMS build
or MOK enrolment — plus NVIDIA's container toolkit, and registers the `nvidia`
runtime with Docker (one Docker restart: DNS/DHCP blip of a few seconds). The
first install needs **one reboot**, because `nouveau` holds the card until then:
the playbook says so, brings the stack up without `llm`, and the run after the
reboot adds it — the service is only rendered once `nvidia-smi` answers.

## Web search & browsing for agents (MCP)

Three containers give every agent on the LAN web access without any API key
or account — the box queries the search engines itself:

- **SearXNG** (`searxng`, AGPL-3.0) — the metasearch engine. Humans can use it
  directly at `http://search.<box>.<domain>`. Settings are deltas to the image
  defaults (`templates/searxng-settings.yml.j2`): JSON output on (the MCP server
  needs it; without it every query is a 403), bot-detection limiter off (LAN only).
- **mcp-searxng** (`mcp-search`, MIT) — tools `searxng_web_search`,
  `searxng_search_suggestions`, `searxng_instance_info` and `web_url_read`
  (fetch a page as Markdown — enough "browsing" for most static pages).
  Runs hardened (own bearer check + Host/Origin allowlists).
- **Playwright MCP** (`mcp-browser`, Apache-2.0, Microsoft) — a real headless
  Chromium for JavaScript-heavy or interactive pages: `browser_navigate`,
  `browser_snapshot` (accessibility tree), `browser_click`, `browser_type`,
  `browser_fill_form`, screenshots, … `--isolated`: each client gets a fresh,
  in-memory profile.

**Connect an agent:** Streamable HTTP, URL `http://mcp-search.<box>.<domain>/mcp`
and/or `http://mcp-browser.<box>.<domain>/mcp`, header
`Authorization: Bearer <mcp_auth_token>` (`ansible-vault view
deploy/group_vars/all/secrets.yml`). For example (Claude Code / most JSON configs):

```json
{
  "mcpServers": {
    "web-search": { "type": "http", "url": "http://mcp-search.koriander15.lan/mcp",
                    "headers": { "Authorization": "Bearer <mcp_auth_token>" } },
    "browser":    { "type": "http", "url": "http://mcp-browser.koriander15.lan/mcp",
                    "headers": { "Authorization": "Bearer <mcp_auth_token>" } }
  }
}
```

**From llama.cpp's chat UI** (`http://llm.<box>.<domain>`): both servers are
**preconfigured for everyone** — `templates/llm-ui-config.json.j2` is passed as
`--ui-config-file`, and the UI copies it (token header included) into a browser's
settings on that browser's **first visit**. A browser that used the chat page
before keeps its own list: delete any manually added copies and press *Reset to
Default* in the settings. Changes to the template only reach new browsers (or a
reset). By hand: Settings → MCP, transport *Streamable HTTP*, custom header
`Authorization` = `Bearer <mcp_auth_token>`; leave the CORS proxy off (it refuses
private addresses).

Trade-off, decided deliberately: these defaults are served from `/props` to
anyone who opens the chat page (it has no login), so **the MCP token is
readable by the whole LAN** — everyone on the network can use both MCP servers,
including the browser container. Keep the token out of anything else, and if
the chat page ever gets an `llm_api_key` or leaves the LAN, revisit this. The browser calls the MCP subdomains cross-origin, so nginx
answers the CORS preflight itself (before the token check) for the origins in
`mcp_cors_origins` — the chat UI's by default — and mcp-searxng allows the same
origins. Another browser-based client needs its origin added there.

**Security.** Playwright MCP has *no authentication of its own*, and its
`browser_run_code_unsafe` tool runs arbitrary JavaScript in its container — so
the token is the boundary: nginx returns 401 without it (the playbook refuses
to run with a token shorter than 32 characters), and there is no published
port. The container is on its own `browser` network shared only with nginx: it
cannot resolve or reach the databases and apps. It *can* still reach the
internet and the LAN by IP (it is a browser), so treat the token like a shell
login. Rotate it in the vault and re-run the playbook.

**Context size.** A full `browser_snapshot` of a big page is large (Wikipedia's
"Coriander" article: ~180k characters) — more than the local LLM's 64k tokens.
Prefer `web_url_read` (Markdown, capped) or `browser_find` on long pages.

## Secrets (ansible-vault)

Every credential lives in `deploy/group_vars/all/secrets.yml`, encrypted with
ansible-vault: 19 values (Pi-hole/Paperless/Outline/authentik/Windmill database
and app secrets, the Hermes API key, Arcane's API + encryption keys, the Samba
password, the restic password, the MCP bearer token and SearXNG's secret key).

Why encrypted in git instead of "just don't commit it": the repository is
**public** on GitHub, so the values must not be in plaintext — and a git-ignored
file would be lost with the laptop, taking the restic password with it, i.e. the
backups it is supposed to protect. Encrypted-and-committed covers both.

```
deploy/
  group_vars/all/
    vars.yml             # every non-secret setting (the former all.yml)
    secrets.yml          # the credentials — vaulted, committed
  secrets.example.yml    # plaintext template, documents every single value
```

Note the layout: once `group_vars/all/` exists, Ansible ignores a sibling
`group_vars/all.yml` completely (the directory takes precedence, merging its
files alphabetically) — that is why the settings file lives *inside* the
directory as `vars.yml` instead of next to it.

- Vault password file: `vault_password_file` in `deploy/ansible.cfg`
  (`~/.ansible/vault-pass`, mode 0600, deliberately outside the repo). **Keep a
  copy in your password manager** — it is the only key to `secrets.yml` *and* to
  the restic repository.
- Inspect / change: `ansible-vault view|edit deploy/group_vars/all/secrets.yml`
  (no `--vault-password-file` needed, the config supplies it).
  `ansible-vault rekey` after replacing the password file.
- Rebuild / second machine: copy `deploy/secrets.example.yml` to
  `group_vars/all/secrets.yml`, fill it in, `ansible-vault encrypt` it, and
  restore the vault password from the password manager.
- **Never re-declare a credential in `vars.yml`** "as a default": the files in
  this directory merge in alphabetical order and the last one wins, so a
  placeholder there would silently override the vaulted value. `pre_tasks`
  asserts the shape of the critical ones (Outline exactly 64 hex chars,
  authentik >= 50, Paperless >= 32, restic >= 16) and aborts before anything is
  provisioned, so a leftover `CHANGEME_*` cannot start a broken container.
- Still placeholders on purpose (the containers start; the first-run checklist
  tells you to change them): `pihole_admin_password`, `samba_password`,
  `paperless_postgres_password`, `outline_postgres_password`,
  `outline_utils_secret`, `authentik_postgres_password`, and the empty
  `outline_smtp_password` / `hermes_model_api_key`.

## Layout

```
deploy/
  inventory                 # target host (edit ansible_host)
  ansible.cfg
  bootstrap-sudo.sh         # one-time: NOPASSWD sudo for ansible_user
                            #   (run ON the box; see Usage step 3)
  group_vars/all/
    vars.yml                # all non-secret configuration (paths, ports, names)
    secrets.yml             # the credentials — ansible-vault encrypted
  secrets.example.yml       # plaintext template for the vaulted file
  sites/homeserver.yml      # the playbook
  files/
    restic-backup.sh        # copied to the host (backup / restore jobs)
    restic-restore.sh
    render-templates.py     # dev helper: render the templates offline to diff
                            #   them against the live files (Ansible's jinja
                            #   settings, incl. nested-var resolution)
  templates/
    docker-compose.yml.j2   # all services, rendered to /opt/homelab/compose/
    nginx.conf.j2           # reverse proxy (one server block per subdomain)
                            #   + the one GET-only Arcane status location
    nginx-index.html.j2     # apex entry page: cards, links, live status, themes
```

### The compose project name

`compose_project` is `compose`, and it is deliberately *not* the container-name
prefix: every service pins `container_name: homelab-<service>`. The value has to
match the `com.docker.compose.project` label on the running containers and the
`<project>_<volume>` names docker already created, because docker keeps both. If it
does not, the playbook's `docker compose up` sees ~20 unknown containers, tries to
create them under those fixed names and dies with
`Conflict. The container name "/homelab-…" is already in use` — the playbook cannot
converge at all — and `restic_paths` names a volume that no container mounts. On
this box the stack was brought up with a plain `docker compose up -d` in
`/opt/homelab/compose`, so compose derived the project from the directory name and
both `compose_*` and `homelab_*` volume sets exist; `compose_*` is the live one.

Read the truth off the box instead of guessing:

```
docker inspect homelab-samba --format '{{index .Config.Labels "com.docker.compose.project"}}'
docker volume ls | grep -E 'arcane-data|windmill_worker'
```

## Usage

1. **Fill in the secrets.** They are the only thing in the vaulted file:
   `ansible-vault edit deploy/group_vars/all/secrets.yml` (each value's
   generator is named in `deploy/secrets.example.yml`). Every non-secret
   setting lives in `deploy/group_vars/all/vars.yml`. See *Secrets*.

2. **Point the inventory at the box.** `deploy/inventory` targets
   `192.168.178.55` as `ansible_user=tom` with the SSH key at
   `/home/tom/.ssh/id_rsa`; edit it for another box or user.

3. **Allow passwordless sudo on the box (once).** The play escalates to root
   (`become: true`), i.e. Ansible calls `sudo -n` with no TTY, so the first task
   fails with `sudo: interactive authentication is required` as long as `tom`
   has no `NOPASSWD` entry. `deploy/bootstrap-sudo.sh` installs that entry:

   ```bash
   cd /home/tom/git/homeserver
   scp deploy/bootstrap-sudo.sh tom@192.168.178.55:/tmp/
   ssh -t tom@192.168.178.55 'bash /tmp/bootstrap-sudo.sh'
   ```

   Both steps are needed — `ssh -t tom@192.168.178.55 'bash -s' <
   deploy/bootstrap-sudo.sh` does **not** work: ssh drops the remote TTY when
   its own stdin is a redirected file ("Pseudo-terminal will not be allocated
   because stdin is not a terminal"), and sudo reads the password from that TTY,
   never from stdin. So the script must first be *on* the box. The script parses
   the fragment with `visudo -c` *before* installing
   it (a syntax error in `/etc/sudoers.d/` disables sudo for every account on
   the box, including the one needed to repair it), installs it 0440 root:root,
   then verifies with the very `sudo -n true` Ansible uses. Idempotent: with
   passwordless sudo already in place it prints the effective rules and exits.
   `bootstrap-sudo.sh [USER] [RULE]` defaults to the invoking user and
   `ALL=(ALL) NOPASSWD:ALL`.

   Why the rule is that broad: Ansible does not run the binaries named in its
   tasks under sudo. It uploads an `AnsiballZ_*.py` payload and executes it via
   `sudo /bin/sh -c`, so a command whitelist cannot cover a play that installs
   packages, writes `/etc` and drives Docker — and `ALL` therefore makes the
   account root-equivalent without a password. Anyone who logs in as it, or
   reads its SSH key, owns the box.

   Prefer to keep the sudo password? Skip this and run the playbook with `-K`
   (`ansible-playbook -K -i inventory sites/homeserver.yml`), or point Ansible at
   a password file with `--become-password-file` / `ANSIBLE_BECOME_PASSWORD_FILE`.

4. **Run:**
   ```bash
   cd /home/tom/git/homeserver/deploy
   ansible-playbook -i inventory sites/homeserver.yml
   ```
   The first run brings up the whole stack. A one-time **first-run checklist** is
   printed at the end.

5. **First-run steps** (each one-time, from the checklist):
   - **Pi-hole:** set the admin password; point LAN devices' DNS at the box.
   - **Paperless:** `docker exec -it homelab-paperless python3 manage.py createsuperuser`
   - **Outline:** first user to log in becomes admin; add a login provider.
   - **Authentik:** open `http://<box>:9000/if/flow/initial-setup/` → create admin.
   - **Hermes:** one-time wizard to add your model provider, keys + chat platform:
     `docker run -it --rm -v /opt/homelab/hermes:/opt/data nousresearch/hermes-agent:latest setup`
     Or keep the model wiring in this repo: set `hermes_model_base_url` (plus
     `hermes_model_api_key`, empty for a keyless endpoint) and `hermes_model_name`
     in `group_vars` and re-run — the playbook passes `OPENAI_BASE_URL` into the
     container (the documented env override for a custom OpenAI-compatible
     endpoint, it wins over Hermes' own `.env`), applies the model ID with
     `hermes config set model.default` (the ID has no env var of its own) and pins
     every `auxiliary.*` task (titles, compression, vision, review, curator, …) to
     the same model. Those default to `provider: auto`, which probes for a Nous
     Portal login first and logs a warning when there is none.
   - **Samba:** connect to `\\<box>\homelab` as `tom`.
   - **Arcane:** open `http://<box>:3552` and create your admin account (first run).
     For the entry page's live status, create an API key there (Environments →
     Local Docker → API keys) and put it in `arcane_api_key` in `group_vars`. Until
     then the page shows `status unavailable` — see *Entry page* above.
   - **Stirling PDF:** open `http://<box>:8081` — the image ships `admin`/`stirling`
     with login **enabled**. Change that password immediately (the whole LAN can
     reach it), or set `stirling_enable_login: false` in `group_vars` for a
     no-login instance. Settings/OCR data live in `/opt/homelab/stirling/`.
   - **Windmill:** open `http://<box>:8001` — first login is
     `admin@windmill.dev`/`changeme`, the superadmin account the image creates on
     first boot; change it, then create a workspace. `BASE_URL` is already
     `http://automation.<box>.<domain>` so webhooks and share links point at the
     proxy.

## Security notes (read before exposing anything)

- `bind_addr` defaults to `127.0.0.1` — services are LAN/localhost only. Put a
  reverse proxy (Caddy/nginx) in front for HTTPS, or change `bind_addr` and
  accept the risk. Do not expose the Hermes API to the internet without an API key
  (`hermes_api_key`).
- The entry page reads live container status through a **single, GET-only nginx
  proxy location** (`/api/containers` on the apex vhost) that injects
  `arcane_api_key` server-side; the browser never holds the key and no other
  Arcane endpoint or method is reachable without a login. The rendered
  `nginx.conf` therefore carries the key and is `0640 root:root`. Whoever has
  that key can control the Docker daemon — treat it like the other secrets
  (`arcane_encryption_key`, `hermes_api_key`, `restic_password`).
- Pi-hole on port 53 is a local DNS sinkhole — keep it LAN-only.
- All `CHANGEME_*` values are placeholders. **Do not ship them.**
- **Stirling PDF and Windmill start with well-known credentials**
  (`admin`/`stirling`, `admin@windmill.dev`/`changeme`) and that password is
  the only thing protecting them on the LAN — change both right after the first
  login. `stirling_enable_login: false` removes Stirling's login entirely, which
  is fine for a single-user box and not fine for anything else.
- **Windmill workers execute your scripts** (`windmill-worker`,
  `windmill-worker-native`). Upstream's default is `privileged: true` +
  `FAVOR_UNSHARE_PID=true`: every job gets its own PID namespace, so it cannot
  read another job's memory or the worker's environment. Drop both only if you
  accept jobs running in-process. The worker has **no** Docker socket mounted —
  add `/var/run/docker.sock` only if scripts must spawn containers, and remember
  that grants them the whole daemon.
- **Disk:** Windmill's server image is ~5.8 GB, Stirling PDF ~3.4 GB. Upstream
  also ships `windmill-extra` (~7.6 GB: LSP autocomplete + debugger websockets) —
  this setup leaves it out on purpose; add it back (plus the `/ws/*` split in
  `nginx.conf.j2`) only if you want autocomplete inside the editor.

## Requirements

- Ansible core ≥ 2.16 on the control node, plus the ansible-vault password
  file configured in `deploy/ansible.cfg` (`~/.ansible/vault-pass`) — without
  it the vaulted secrets and the restic repository stay unreadable.
- SSH access to the box as `ansible_user` (`tom`) **and passwordless sudo for
  that user** — the play escalates with `become: true`. `deploy/bootstrap-sudo.sh`
  sets that up; see *Usage* step 3.
- A Debian/Ubuntu target with Docker. The local LLM (`llm_enabled`, on by
  default) needs an NVIDIA card — the reference box's RTX 3050 6GB; the playbook
  installs the driver and the container toolkit itself (see *Local LLM*).
- ~9 GB free disk for the container images (Windmill ~5.8 GB, Stirling PDF
  ~3.4 GB).
