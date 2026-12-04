# Kubernetes cluster

A single k3s node (Arch Linux, amd64), managed by Flux from this repo.
Pushing to `master` is the deploy. Values that git doesn't hold come from
`pass` (`secretspec/machines/default/<KEY>`):

| Key | Used by |
|---|---|
| `K3S_TOKEN`, `CLUSTER_NODE_IP`, `CLUSTER_NODE_NAME`, `SECRET_DOMAIN` | `just kube k3s-install` ([k3s/config.yaml](k3s/config.yaml)) |
| `K3S_KUBECONFIG` | `just kube kubeconfig`, `just kube kubeconfig-save` |
| `SECRET_DOMAIN`, `SEERR_HOSTNAME`, `SERVER_HOSTNAME`, `RATHOLE_SERVER_SERVICES_SLSKD_PORT` | Secret `cluster-settings` in every namespace (Flux substitutes them) |
| the keys in `apps/<ns>/<app>/secrets/secretspec.toml` | `just kube secrets`; the backup's (B2, restic) also `just kube restic` |
| `CLOUDFLARE_DNS_TOKEN` | cert-manager's DNS-01: a Cloudflare token with Zone.DNS:Edit and Zone:Read on the domain's zone only |

## Rebuild from scratch

### 1. k3s, from the workstation

```sh
ssh -t <node> sudo /usr/local/bin/k3s-uninstall.sh   # only when reinstalling
just kube k3s-install <node> [version]
ssh <node> systemctl status k3s
```

The recipe runs [k3s/install.sh](k3s/install.sh) on the node over SSH. It
stops on a host without the config's `bind-address` or with Arch's `k3s-bin`.
k3s's own Traefik, Helm controller, Gateway API CRDs, servicelb and
RuntimeClasses are disabled: Flux installs Traefik and the CRDs, and
nothing is a LoadBalancer (Traefik is reached through rathole, and the
internal listener through a hostPort; see [Internal hosts](#internal-hosts-lan-and-tailnet)).
`K3S_TOKEN` only has to be kept to join more nodes.

### 2. Kubeconfig, on the workstation

A new install has new certificates:

```sh
just kube kubeconfig-save <node>     # <node>: the node's SSH destination
just kube kubeconfig [name]          # merges it into your kubeconfig as <name> (default: CLUSTER_NODE_NAME)
kubectl get nodes
```

### 3. Secrets and Flux

Before the first start, create the hostPath directories of the apps that
run as 1000:1000 (slskd, LLDAP, Atuin, Memos, Nogon, Readeck, Immich,
Recyclarr, the CrowdSec web UI):
`ssh <node> sudo install -d -o 1000 -g 1000 /opt/slskd /opt/lldap /opt/atuin /opt/memos /opt/nogon /opt/readeck /opt/immich /opt/immich-ml /opt/recyclarr /opt/crowdsec-web-ui`.

```sh
just kube bootstrap   # just kube secrets, then Flux Operator + FluxInstance (helm)
just kube sync
just kube failing     # expect nothing; the first sync takes minutes (Helm charts)
just kube routes      # every Gateway and HTTPRoute accepted
```

Secrets go in first, so Flux never reconciles without `cluster-settings`.
The operator installs Flux, which syncs `kubernetes/flux/cluster`. Order is
enforced by `dependsOn`:

- gateway-api → traefik;
- traefik and the `o11y` forward-auth → kube-prometheus-stack →
  kube-prometheus-stack-rules, blackbox-exporter, recyclarr and
  `flux-system`'s alerts;
- cloudnative-pg → postgres → miniflux, memos, immich and authelia (which
  also waits for lldap);
- crowdsec → its web UI;
- cert-manager → its ClusterIssuers → the wildcard certificate (Secret
  `wildcard-tls` in `traefik`). A rebuild issues a new certificate: Let's
  Encrypt allows 5 for the same names per week.

### 4. Data not in git

The nightly backup (04:00, `apps/backup/restic`) sends restic snapshots,
encrypted with `RESTIC_PASSWORD`, to a B2 bucket, keeping 7 daily, 4 weekly
and 6 monthly; a failed run is reported on Telegram. It holds:

- `pg_dump`s of the miniflux, authelia, memos and immich databases;
- `/opt/slskd` without `downloads/` and `incomplete/`;
- `/opt/lldap` (LLDAP's users and groups);
- `/opt/atuin` (Atuin's SQLite database, copied live; its clients also keep
  their whole history);
- `/opt/memos` (Memos' local attachments);
- `/opt/nogon` (Nogon's index of visited pages, copied live);
- `/opt/readeck` (Readeck's SQLite database and saved articles, copied live);
- `/opt/immich` (Immich's photos and videos, copied live), without
  `thumbs/` and `encoded-video/`, which Immich rebuilds from the originals
  (Administration, Job Queues: Generate Thumbnails and Transcode Videos,
  All), and without `backups/`. Turn Immich's own database dumps off in
  Administration, Settings, Database Dump Settings: they need a superuser,
  which the immich role isn't.
- `/opt/recyclarr` (which Sonarr and Radarr items Recyclarr created, copied
  live: it syncs at 05:00). Without it, Recyclarr adopts them again by name.

Not backed up, and started over on a rebuild: slskd's shared media,
CrowdSec (its bans rebuild themselves; the web UI's settings), Prometheus's
metrics, Alertmanager's silences and Immich's downloaded models
(`/opt/immich-ml`).

```sh
just kube restic snapshots                 # restic comes from `mise install`
kubectl -n backup create job --from=cronjob/restic restic-manual   # back up now

# miniflux, once postgres runs again
just kube restic dump latest /dump/miniflux.dump > /tmp/miniflux.dump
kubectl -n db exec -i postgres-1 -c postgres -- \
  pg_restore --clean --if-exists --no-owner --role=usrminiflux -d miniflux < /tmp/miniflux.dump
kubectl -n default rollout restart deploy/miniflux

# authelia (WebAuthn devices; the storage encryption key in pass must match)
just kube restic dump latest /dump/authelia.dump > /tmp/authelia.dump
kubectl -n db exec -i postgres-1 -c postgres -- \
  pg_restore --clean --if-exists --no-owner --role=authelia -d authelia < /tmp/authelia.dump
kubectl -n auth rollout restart deploy/authelia

# memos: the database, then its attachments as a hostPath app below
just kube restic dump latest /dump/memos.dump > /tmp/memos.dump
kubectl -n db exec -i postgres-1 -c postgres -- \
  pg_restore --clean --if-exists --no-owner --role=memos -d memos < /tmp/memos.dump

# immich: the database, then its photos as a hostPath app below. Errors on
# the EXTENSION entries are expected: the operator owns the extensions.
kubectl -n default scale deploy/immich --replicas=0
just kube restic dump latest /dump/immich.dump > /tmp/immich.dump
kubectl -n db exec -i postgres-1 -c postgres -- \
  pg_restore --clean --if-exists --no-owner --role=immich -d immich < /tmp/immich.dump

# A hostPath app: app=slskd, app=atuin, app=memos, app=nogon, app=readeck,
# app=immich or app=recyclarr with ns=default, or app=lldap ns=auth (LLDAP's key_seed in pass
# must be the backup's).
kubectl -n $ns scale deploy/$app --replicas=0
just kube restic restore latest --include /data/$app --target /tmp/restore
rsync -a --chown=1000:1000 --rsync-path='sudo rsync' /tmp/restore/data/$app/ <node>:/opt/$app/
kubectl -n $ns scale deploy/$app --replicas=1
```

## Upgrades

Renovate (`.renovaterc.json5`) opens a labelled PR for each new version;
the Check workflow renders and validates it and shows the rendered diff
against the base branch. Read the release notes before merging. Where
versions live:

- **Flux:** `distribution.version` in
  `apps/flux-system/flux-instance/app/helmrelease.yaml` (a minor range:
  patches apply on their own, a new minor is a manual bump).
- **Charts:** `ref.tag` in the app's `app/ocirepository.yaml`.
- **Images:** `image.tag` in the app's `app/helmrelease.yaml`.
- **Gateway API CRDs:** `ref.tag` in
  `apps/kube-system/gateway-api/app/gitrepository.yaml`.
- **Postgres:** `cluster.imageName` in `apps/db/postgres/app/helmrelease.yaml`,
  CloudNativePG's image with pgvector and VectorChord for Immich, tagged
  `<postgres>-<vectorchord>`. Renovate raises the Postgres part within 16.x
  (like the backup's `pg_dump`); a change restarts the instance for about a
  minute. Avoid 04:00 (the backup). A new VectorChord is a manual bump
  within Immich's supported range, then, with immich scaled to 0:
  `kubectl -n db exec -i postgres-1 -c postgres -- psql -d immich -c 'ALTER EXTENSION vchord UPDATE' -c 'REINDEX INDEX face_index' -c 'REINDEX INDEX clip_index'`.
- **k3s:** not tracked by Renovate. Bump `k3s_version` in `mod.just`, then
  `just kube k3s-install <node>`, one minor at a time.

Before pushing: `just kube check` (renders and validates everything
offline), `just kube render hr <name>`, `just kube diff [base]`. A failed
upgrade is retried twice and rolled back (`cluster-apps`,
`flux/cluster/ks.yaml`).

## Values shared with the server

- **The Soulseek port** (`RATHOLE_SERVER_SERVICES_SLSKD_PORT`): the server's
  rathole and `ufw`, the rathole client, and slskd's Service and
  `listen_port`. After changing it: `just server apply <host> rathole-server`,
  `just kube secrets`, `just kube sync`, then `bin/check-soulseek-port.py`
  (checks the whole path from Soulseek's peers to slskd).
- **shadowsocks** (`SHADOWSOCKS_PORT`, `SHADOWSOCKS_PASSWORD`, a
  `2022-blake3-aes-256-gcm` key from `openssl rand -base64 32`): the server's
  `ssserver` and slskd's `sslocal`. After changing either:
  `just server apply <host> shadowsocks`, `just kube secrets slskd`.
- **The tunnel's `alertmanager` service:** the rathole client forwards
  `alertmanager-operated.o11y:9093` to the server's `127.0.0.1:32093`, which
  Gatus queries. After changing either end: `just kube secrets rathole-client`,
  `just server apply <host> rathole-server`.
- **The osewa port** (`OSEWA_PORT`, TCP and UDP): the server's rathole and
  `ufw`, the rathole client, and on the node both osewa, which must listen
  on it (its server advertises its own UDP port for QUIC), and moshi-hook,
  which tells Moshi where to dial. After changing it:
  `just server apply <host> rathole-server`,
  `just kube secrets rathole-client`, `just moshi serve` on the node (then
  `just moshi status`), and `just moshi login` on each laptop that opens
  the node's sessions from its terminal. `serve` picks the port by hostname:
  `OSEWA_PORT` on the node, osewa's default 7322 on a laptop (LAN or tailnet).

## Internal hosts (LAN and tailnet)

Routes attached to the Gateway's `internal` listener answer only at
`<app>.internal.<domain>`, on port 443 of every node address: a hostPort
on Traefik's pod, not the server. Memos, Nogon and Readeck use it. Two things outside git
make the names reach it:

- **DNS:** a DNS-only Cloudflare record `*.internal.<domain>` → the node's
  LAN address (`CLUSTER_NODE_IP`). It is public, but the private address
  leads nowhere off the LAN. A router with DNS rebinding protection drops
  such answers: allow `internal.<domain>` there.
- **Tailscale:** the node advertises its own LAN address as a subnet route,
  so tailnet devices away from home reach it:
  `sudo tailscale set --advertise-routes=<CLUSTER_NODE_IP>/32` (the flag
  replaces the node's advertised routes: list any others too), then approve
  the route in Tailscale's admin console. Linux clients need
  `tailscale set --accept-routes`; the other platforms accept by default.
  Tailnet ACLs decide which devices get through.

Check from a LAN or tailnet device: `curl -sI https://memos.internal.<domain>/healthz`.

## ttyd on a laptop (`tty.<domain>`)

`tty.<domain>` is a [ttyd](https://github.com/tsl0922/ttyd) web terminal for
a laptop's tmux session, behind Authelia (LLDAP admins). The
route's Service has no pod: its endpoint is the node's pod-network address
`10.42.0.1` (k3s's default; check `ip -4 addr show cni0`), port 7681.

`just ttyd serve` on a laptop starts ttyd on its loopback and opens
`ssh -R 10.42.0.1:7681:127.0.0.1:7681` to the node, the same way `just moshi
login` reaches it (through the server). Stop it with Ctrl-C. Any laptop
works, one at a time: while one forward is up, a second `serve` fails.

ttyd runs with `-H Remote-User` ([Auth Proxy][ttyd-auth]): it trusts any
request carrying that header, which Traefik overwrites with Authelia's
answer. So the forward must listen on the pod bridge only, never on the
node's LAN address, and nothing else in the cluster may be trusted to reach
it. One-time, on the node, so that a client may pick the listen address
(in `sshd_config` itself: a drop-in is ignored when the file has no
`Include /etc/ssh/sshd_config.d/*.conf` line):

```sh
echo 'GatewayPorts clientspecified' | sudo tee -a /etc/ssh/sshd_config
sudo sshd -t
sudo systemctl reload sshd   # the unit is `ssh` on Debian and Ubuntu
```

The node's sshd must allow remote forwarding (`AllowTcpForwarding` is
`yes` by default). Without a session, the page answers 502.

[ttyd-auth]: https://github.com/tsl0922/ttyd/wiki/Auth-Proxy

## Troubleshooting

```sh
just kube failing
just kube routes
just kube events
just kube logs
just kube tree
just kube ui          # Flux web UI on http://localhost:9080, read-only
kubectl -n flux-system get fluxinstance flux
```

- **A Kustomization fails with an unset variable:** `cluster-settings` is
  missing in its namespace (run `just kube secrets`), or a literal `${` needs
  to be `$${`.
- **A changed Secret isn't picked up:** pods read Secrets at start. Reloader
  restarts those annotated `reloader.stakater.com/auto: "true"` (miniflux,
  memos, nogon, readeck, immich, slskd, recyclarr, rathole-client, lldap, authelia, crowdsec-web-ui; authelia also on
  its ConfigMap), and CrowdSec's LAPI and Traefik on their CrowdSec Secrets.
  Alertmanager reads its Telegram Secret at each send. Anything else:
  `kubectl -n <ns> rollout restart deploy/<app>`.
- **The certificate isn't Ready:** `kubectl -n traefik describe certificate wildcard`,
  then the challenges it lists (`kubectl get challenges -A`). A Cloudflare
  error is usually the token (expired, or missing Zone.DNS:Edit); after
  replacing it in pass, `just kube secrets cert-manager`. To test without
  Let's Encrypt's production limits, point the Certificate's `issuerRef` at
  `letsencrypt-staging`.
- **A site answers 403 to one address:** CrowdSec banned it. See why on
  `crowdsec.<domain>` or with
  `kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli decisions list`;
  lift it with `cscli decisions delete --ip <ip>`. Traefik's bouncer pulls
  the ban list every minute and blocks nothing new while LAPI is down.
  Traefik fetches the bouncer plugin from GitHub at every start: if that
  fails, the new pod doesn't start
  (`kubectl -n traefik logs deploy/traefik -c fetch-crowdsec-bouncer`).
- **`KubeDeploymentReplicasMismatch` or `KubePodNotReady` for
  `crowdsec-agent` after a node reboot:** the pod kept its name and can't
  register it again ("user already exist",
  [helm-charts#252](https://github.com/crowdsecurity/helm-charts/issues/252),
  fixed by the chart's 2.0). Delete its machine, then the pod:
  `kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli machines delete <agent pod name>`,
  then `kubectl -n crowdsec delete pod <agent pod name>`.
