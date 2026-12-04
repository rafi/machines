# Architecture

Two machines, one repository, no secrets in git.

- **The server** is a small public VPS. It forwards traffic into the
  cluster without decrypting it, proxies slskd's outgoing connections and
  checks the cluster from outside ([Gatus]). Its services run under systemd
  and are deployed over SSH.
- **The cluster** is a single-node [k3s] cluster at home, behind CGNAT. It
  runs the applications. [Flux] reconciles it from this repository.
- **[pass]** holds every secret and every private value (domain, host names,
  emails, ports). [secretspec] reads them at deploy time; git only holds the
  key names.

```mermaid
flowchart LR
  ws["Workstation<br/>just + pass"]
  gh[("GitHub<br/>this repo")]
  subgraph vps["The server (public)"]
    nginx["nginx"]
    rs["rathole server"]
    ss["shadowsocks"]
    gatus["Gatus"]
  end
  subgraph home["The cluster (home, CGNAT)"]
    flux["Flux"] --> apps["apps"]
    rc["rathole client"]
    auth["Authelia + LLDAP"]
  end
  ws -- "git push" --> gh
  flux -- "pull" --> gh
  ws -- "just server apply (SSH)" --> vps
  ws -- "just kube secrets" --> home
  rc -- "outbound TLS tunnel" --> rs
```

## Traffic

The cluster has no public address. A [rathole] client inside the cluster
dials out to the server and holds a TLS tunnel open; the server exposes
the tunnel's services on local ports.

The tunnel's services: `ingress-tls` and `ssh` (behind nginx on 443),
`alertmanager` (Alertmanager on the server's loopback `127.0.0.1:32093`,
for Gatus), slskd's listen port (public) and [osewa] on the node (public,
TCP and UDP on one private port, so QUIC reaches it; the UDP leg rides
the tunnel's TCP from the server home).

[Gatus] on the server checks, every minute, that Alertmanager's
always-firing `Watchdog` alert is active and not silenced (so the tunnel,
Prometheus and Alertmanager all work), and that each public app answers 200
or 302 over HTTPS with a certificate valid for more than 7 days. After 3
failures it alerts on Telegram, the cluster's chat, on its own: it still
works when the cluster can't. Its UI is on the server's loopback,
`127.0.0.1:8080`.

```mermaid
flowchart LR
  user(["Client"]) -- ":443" --> stream
  lan(["LAN or tailnet client"]) -- ":443 on the node" --> gwi
  user -- "osewa (TCP + UDP)" --> rs
  subgraph vps["The server"]
    stream["nginx stream<br/>ssl_preread, PROXY header"] -- "TLS (untouched)" --> rs["rathole server"]
    stream -- "not TLS (SSH)" --> rs
  end
  subgraph home["The cluster"]
    rc["rathole client"] -- ":443 TLS + PROXY" --> gw["Traefik<br/>Gateway (websecure)"] --> route["HTTPRoute"] --> svc["Service"]
    gwi["Traefik<br/>Gateway (internal)"] --> route
    gw -. "ForwardAuth" .-> authelia["Authelia"] -. "LDAP" .-> lldap["LLDAP"]
    gw -. "ban list (stream)" .-> lapi["CrowdSec LAPI"]
    agent["CrowdSec agent"] -. "logs (Kubernetes API)" .-> gw & authelia
    agent --> lapi
    rc --> sshd["node sshd"]
    rc --> osewa["node osewa"]
  end
  rs == "tunnel (client-initiated)" === rc
```

1. **Port 443 is shared.** nginx's [stream module][ssl_preread] peeks at
   the first bytes of each connection and adds a PROXY protocol header with
   the client's address: SSH goes to the SSH service in the tunnel (the
   header stripped first), TLS untouched through the tunnel to Traefik.
   Port 80 only redirects to HTTPS. A DNS-only wildcard record at
   Cloudflare (`*.<domain>`) points every host name at the server, so a new
   host needs no DNS change; the apex has a record of its own.
2. **TLS ends in the cluster.** Traefik's `websecure` listener holds the
   wildcard certificate from cert-manager and reads the client's address
   from the PROXY header. The server holds no certificate for the sites.
3. **Authentication happens at the Gateway.** Protected routes use the
   `authelia` ForwardAuth Middleware
   ([`kubernetes/components/forward-auth`](../kubernetes/components/forward-auth));
   Authelia checks users against LLDAP and serves its portal at
   `auth.<domain>`.
4. **Routing happens in the cluster.** Each app attaches an `HTTPRoute` to
   `websecure`; `init.` and `req.` are redirect routes.
5. **Abusive addresses are blocked at the Gateway.** [CrowdSec]'s agent
   reads Traefik's access log and Authelia's login attempts and bans the
   addresses behind scans, CVE probes and brute force; LAPI adds CrowdSec's
   community blocklist. A bouncer plugin on `websecure` (`crowdsec@file`)
   answers 403 to banned addresses on every host. It keeps the last ban list
   in memory and lets everything else through when LAPI is down.
6. **Internal hosts skip the server.** Traefik's `internal` listener
   answers `*.internal.<domain>` on port 443 of every node address (a
   hostPort), for the LAN and, through the node's Tailscale subnet route,
   the tailnet. A route picks it with `sectionName: internal`: Memos,
   Nogon and Readeck. Setup:
   [Internal hosts](../kubernetes/README.md#internal-hosts-lan-and-tailnet).

### Soulseek

[slskd] needs inbound peers and must not advertise the home address:

- **Outbound:** an [sslocal] container in slskd's pod is its SOCKS5 proxy
  (`localhost:1080`) and carries each connection, encrypted, to
  [shadowsocks-rust] on the server, so peers see the server's address.
- **Inbound:** the listen port is a rathole service, so the server accepts
  the connection and the tunnel carries it to slskd.

The Soulseek port and shadowsocks' port and key come from pass and are
shared by the server and the cluster; see
[Values shared with the server](../kubernetes/README.md#values-shared-with-the-server).

## The cluster

| Layer | Component |
|---|---|
| Distribution | [k3s], single node; its bundled Traefik, Helm controller, Gateway API CRDs, servicelb and RuntimeClasses are disabled ([`k3s/config.yaml`](../kubernetes/k3s/config.yaml)) |
| GitOps | [Flux], installed and upgraded by the [Flux Operator] from a `FluxInstance` |
| Ingress | [Traefik] implementing the [Gateway API]; its `websecure` listener terminates TLS for every public host, its `internal` listener for `*.internal.<domain>` (LAN and tailnet only), both with the wildcard certificate |
| Certificates | [cert-manager]: `<domain>`, `*.<domain>` and `*.internal.<domain>` from Let's Encrypt, DNS-01 on Cloudflare with a token limited to the zone's DNS |
| Database | [CloudNativePG] operator and one Postgres cluster (its image adds pgvector and VectorChord, for Immich) |
| Apps | [app-template] HelmReleases: miniflux, slskd, [Atuin] sync server (`atuin.<domain>`, its own accounts, no Authelia), [Memos] (`memos.internal.<domain>`, its own accounts, data in Postgres), [Nogon] (`nogon.internal.<domain>`, full-text search of visited pages, its access token), [Readeck] (`readeck.internal.<domain>`, read later and bookmarks, its own accounts), [Immich] (`photos.<domain>`, photos and videos, its own accounts, no Authelia, data in Postgres with VectorChord and `/opt/immich`), rathole client, [LLDAP], [Authelia] (storage in Postgres), [CrowdSec web UI] (`crowdsec.<domain>`), [Homepage] (`home.<domain>/`, behind Authelia: a tile per HTTPRoute annotated `gethomepage.dev/enabled`, with its pods' status, through a read-only ClusterRole; a Cluster health tile of Prometheus queries: firing alerts, Flux objects not ready, failed probes, last backup; links to the repo and providers; search, weather at the browser's location, clock); echo from its own chart; [Recyclarr] from its own chart (no route: syncs TRaSH Guides into Sonarr and Radarr on the seedbox daily, a failed sync alerts) |
| Security | [CrowdSec] agent and LAPI from CrowdSec's chart; Traefik's [bouncer plugin][crowdsec-bouncer], fetched from GitHub at its pinned tag when Traefik starts |
| Operations | [Reloader] restarts pods when their Secrets change; [Renovate] opens update PRs; CI runs `just kube check`; Flux errors go to Alertmanager, which sends them to Telegram |
| Monitoring | [kube-prometheus-stack] in `o11y`: Prometheus (14 days, 10Gi `local-path`), Alertmanager (to Telegram), kube-state-metrics, node-exporter, Grafana (default dashboards plus Node Exporter Full, Flux and dotdc's Kubernetes Views in a Community folder, downloaded at start; no persistence); `grafana.`, `prometheus.` and `alertmanager.<domain>` behind Authelia, Grafana logging in Authelia's user (auth proxy) and only for `lldap_admin`; the k3s-embedded control plane (API server, scheduler, controller-manager, proxy) is not scraped, and there is no etcd (SQLite). Flux readiness rules and the Flux controllers' PodMonitor in `kube-prometheus-stack-rules`; [blackbox-exporter] probes the server from home; [Gatus] on the server watches the cluster from outside |
| Backups | Nightly [restic] CronJob: `pg_dump`s of miniflux, authelia, memos and immich, `/opt/slskd`, `/opt/lldap`, `/opt/atuin`, `/opt/memos`, `/opt/nogon`, `/opt/readeck`, `/opt/immich` (without its thumbnails and transcoded videos) and `/opt/recyclarr`, encrypted on the node, to Backblaze B2 |

The FluxInstance makes Flux sync [`kubernetes/flux/cluster`](../kubernetes/flux/cluster), whose `cluster-apps`
Kustomization applies every namespace in
[`kubernetes/apps`](../kubernetes/apps), the layout of
[onedr0p/home-ops]:

```
kubernetes/apps/<namespace>/
├── kustomization.yaml     namespace + the apps' ks.yaml
├── namespace.yaml
└── <app>/
    ├── ks.yaml            Flux Kustomization (dependsOn, path)
    ├── app/               HelmRelease + chart source
    └── secrets/           Secret templates, applied by just, never by Flux
```

Dependencies are explicit `dependsOn` edges:

```mermaid
flowchart LR
  gw["gateway-api"] --> traefik --> fa["forward-auth"] --> echo & slskd & miniflux & lldap & webui["crowdsec-web-ui"] & kps["kube-prometheus-stack"] & homepage
  kps --> rules["kube-prometheus-stack-rules"] & bbe["blackbox-exporter"] & recyclarr
  crowdsec --> webui
  traefik --> redirects & atuin & memos & nogon & readeck & immich
  cnpg["cloudnative-pg"] --> postgres --> miniflux & authelia & memos & immich
  lldap --> authelia
  traefik --> authelia
  cm["cert-manager"] --> issuers["cert-manager-issuers"] --> certificate
```

Rebuild steps, upgrades and troubleshooting are in
[`kubernetes/README.md`](../kubernetes/README.md).

## Secrets and private values

```mermaid
flowchart LR
  pass[("pass")] --> ss["secretspec<br/>(keys in secretspec.toml)"]
  ss --> s1["just kube secrets<br/>→ Kubernetes Secrets"]
  ss --> s2["just kube secrets<br/>→ cluster-settings"]
  ss --> s3["just server apply<br/>→ rendered files + .env"]
  s2 -. "postBuild substitution" .-> flux["Flux"]
```

- **Nothing secret is in git**, encrypted or not. Each consumer has a
  `secretspec.toml` naming its keys; values live in `pass` under
  `secretspec/machines/default/<KEY>`.
- **Flux substitutes non-secret settings only**: `SECRET_DOMAIN`,
  `SEERR_HOSTNAME`, `SERVER_HOSTNAME` (the server blackbox-exporter probes)
  and slskd's
  Soulseek port (`RATHOLE_SERVER_SERVICES_SLSKD_PORT`), from the
  `cluster-settings` Secret in each namespace
  ([post-build substitution][flux-subst]). Strict substitution fails a
  Kustomization on any unknown `${VAR}`.
- **Secret values never pass through Flux.** `just kube secrets` renders the
  templates in `secrets/` and applies them server-side.
- **Rendering is scoped.** [envsubst] only replaces the keys of the
  matching spec, so nginx's `$host` or a shell's `$1` stay intact.
- **Binary secrets** (the rathole TLS identity) are stored base64-encoded;
  a rendered `*.b64` file is decoded with mode `600`.

## The server's apps

Each service on the server is one directory, deployed by `just server
apply` (`server/mod.just`):

```
server/<app>/
├── secretspec.toml     keys the app needs
├── files/              config, rendered at deploy
├── units/              systemd units, copied unrendered
└── installer.sh        runs on the server
```

A deploy:

```mermaid
sequenceDiagram
  participant W as Workstation
  participant P as pass
  participant S as The server
  W->>P: secretspec export --format shell (app's keys) → .env.sh
  W->>W: .env.sh → .env in EnvironmentFile= syntax
  W->>W: stage files/ in a temp dir, render, decode *.b64
  W->>W: add units/ (unrendered)
  W->>S: rsync to /tmp/<app>/
  W->>S: functions.sh + installer.sh over SSH stdin
  S->>S: install, validate config, restart, health check
```

Units stay unrendered: systemd expands their `${VAR}` from an
`EnvironmentFile` (the `.env`, written in systemd's own quoting by
`env_systemd`), so a rendered unit would hold the secret. Installers run with
`set -eux`; [`load_env`](../server/functions.sh) sources the `.env.sh`, whose
values are single-quoted, with tracing paused.

## Provisioning

| Step | Command | Source |
|---|---|---|
| Create the server | `bin/create-server.sh` | DigitalOcean droplet |
| Harden it | `just server setup root@<ip>` | [`server/etc`](../server/etc): sshd, fail2ban, sysctl, modprobe (no SCTP), apt (reboot at 03:00 UTC when an upgrade needs it) |
| Deploy its apps | `just server apply <host>` | [`server/mod.just`](../server/mod.just) |
| Install k3s | `just kube k3s-install <node>` | [`kubernetes/k3s`](../kubernetes/k3s) |
| Bootstrap Flux | `just kube bootstrap` (runs `just kube secrets` first) | [`kubernetes/apps/flux-system`](../kubernetes/apps/flux-system) |

The server's host name and SSH port never appear in the repository: the
host is an argument (an SSH alias works), the port comes from `pass`.

## Decisions

| Decision | Why | Cost |
|---|---|---|
| Secrets only in `pass` | Nothing to leak from git, even if the repo goes public | Deploys need the workstation's GPG key |
| [just] instead of Ansible/Terraform | Plain shell, readable, no agent or state | Idempotency is each installer's job |
| Edge on a VPS, apps at home | CGNAT; home address stays private | One extra hop; the tunnel is a single point of failure |
| TLS ends in the cluster | Certificates, routes and auth live under Flux and Renovate; the server holds no certificate | The server can't serve anything when the tunnel is down |
| Auth at the Gateway | One login for every site (Traefik ForwardAuth to Authelia) | Cluster-internal traffic is not authenticated |
| Wildcard DNS record | A new host is only an `HTTPRoute`; DNS doesn't reveal which hosts exist, as the wildcard certificate keeps them out of CT logs | Every name resolves: typos and scanners reach Traefik and get a 404 |
| CrowdSec's bouncer fails open | A LAPI outage never takes the sites down | Bans made during an outage, or before a Traefik restart, wait for LAPI |
| Internal listener on a hostPort | Private apps on the same Gateway, certificate and route model as the public ones, with no DNS server: one wildcard record to the node's LAN address | Traefik restarts stop the old pod first (a few seconds down); the private address is in public DNS |
| slskd's outbound through shadowsocks | Peers see the server's address; the link is encrypted and the port answers only the key | One more service on the server; its version is pinned twice (installer and image) |
| Gatus on the server | A watcher outside the cluster: it reports a dead tunnel, cluster or Alertmanager, which can't report themselves | One more service on the server; no release binary, so a deploy pulls it from upstream's image with `crane` |
| Pinned versions | Upgrades only after reading release notes | Manual bumps for the server's apps (Renovate ignores `server/`); nginx is the exception, unattended-upgrades applies Ubuntu's security updates |

## References

- [k3s] · [Flux] · [Gateway API] · [Traefik] · [cert-manager] · [CloudNativePG] · [app-template] · [Reloader] · [Renovate] · [restic] · [CrowdSec]
- [rathole] · [nginx `ssl_preread`][ssl_preread] · [Authelia] · [LLDAP] · [shadowsocks-rust] · [Gatus] · [osewa]
- [pass] · [secretspec] · [just] · [envsubst] · [Flux post-build substitution][flux-subst]
- [onedr0p/home-ops], whose cluster layout this follows

[app-template]: https://bjw-s-labs.github.io/helm-charts/docs/app-template/
[Atuin]: https://atuin.sh
[Authelia]: https://www.authelia.com/integration/proxies/traefik/
[cert-manager]: https://cert-manager.io
[CloudNativePG]: https://cloudnative-pg.io
[CrowdSec]: https://docs.crowdsec.net
[CrowdSec web UI]: https://github.com/TheDuffman85/crowdsec-web-ui
[crowdsec-bouncer]: https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin
[envsubst]: https://www.gnu.org/software/gettext/manual/html_node/envsubst-Invocation.html
[blackbox-exporter]: https://github.com/prometheus/blackbox_exporter
[Flux]: https://fluxcd.io
[Flux Operator]: https://fluxoperator.dev
[flux-subst]: https://fluxcd.io/flux/components/kustomize/kustomizations/#post-build-variable-substitution
[Gatus]: https://github.com/TwiN/gatus
[Gateway API]: https://gateway-api.sigs.k8s.io
[Homepage]: https://gethomepage.dev
[just]: https://just.systems
[k3s]: https://k3s.io
[Immich]: https://immich.app
[LLDAP]: https://github.com/lldap/lldap
[Memos]: https://usememos.com
[Nogon]: https://nogon.eu
[Readeck]: https://readeck.org
[Recyclarr]: https://recyclarr.dev
[shadowsocks-rust]: https://github.com/shadowsocks/shadowsocks-rust
[sslocal]: https://github.com/shadowsocks/shadowsocks-rust#sslocal
[onedr0p/home-ops]: https://github.com/onedr0p/home-ops
[pass]: https://www.passwordstore.org
[osewa]: https://github.com/rjyo/osewa
[Reloader]: https://github.com/stakater/Reloader
[Renovate]: https://docs.renovatebot.com
[kube-prometheus-stack]: https://github.com/prometheus-community/helm-charts/tree/main/charts/kube-prometheus-stack
[rathole]: https://github.com/rapiz1/rathole
[restic]: https://restic.net
[secretspec]: https://secretspec.dev
[slskd]: https://github.com/slskd/slskd
[ssl_preread]: https://nginx.org/en/docs/stream/ngx_stream_ssl_preread_module.html
[Traefik]: https://doc.traefik.io/traefik/routing/providers/kubernetes-gateway/
