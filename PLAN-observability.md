# PLAN — observability VM (ClickHouse + ClickStack) and host telemetry from every machine

Status: proposal, nothing written. No config exists yet; this file is the review artifact.
Owner: jim. Written against the repo state at `c303560` (hyper + plex/edge/agent/arr).

## 0. What this adds

One more guest — `observability` on VLAN 20 (`10.20.0.50`) — running ClickHouse and
ClickStack (the UI is still HyperDX), plus a small OpenTelemetry collector on **every**
machine in the lab (hyper and all five guests) that ships host metrics and journald logs
to it over OTLP.

Everything stays inside the lab. No WAN exposure, no TLS certificate work, no second
database to look after.

### Reality checks first

Three things in the ask need correcting or narrowing before the design:

1. **"ClickHouse and ClickStack" is one deployment, not two.** ClickStack *is* the
   packaging: ClickHouse + HyperDX UI + an OTel collector + MongoDB. You are not choosing
   between them and you do not install ClickHouse separately — ClickStack's schema and
   migrations own the tables, and hand-managing a stock ClickHouse underneath it is how you
   get a UI that cannot read its own data. There is also no NixOS module for it, and there
   should not be: the schema is the vendor's to migrate. So: a pinned container, not a
   `services.clickhouse` from nixpkgs.
2. **The all-in-one image is labelled "for local evaluation and testing".** Their
   production guidance is split components (separate ClickHouse, UI, collector, Mongo
   containers, dedicated CH user, externalised config). At six machines and a few GB a
   month, the all-in-one is the right call — one container, one tag to bump, one set of
   volumes — and §3.2 says exactly what the split costs if we ever need it. Say it plainly
   rather than pretending the simple option is the blessed one.
3. **HyperDX's metric ergonomics are weaker than Grafana's.** Log search is excellent,
   traces fine, system-metric dashboards are workable but you will build them by hand, and
   there is no Node Exporter-style prebuilt dashboard to import. That is an acceptable
   trade for one box holding both signals — Grafana over the same ClickHouse is the escape
   hatch, and it is cheap to take later because the collector config lives on the agents,
   not in the UI.

Also, plainly: **memory is the binding constraint on this box, not CPU or disk.** hyper is
32 GiB, and after `1a9bbaa` the guests hold 18 GiB (plex 8, arr 4, agent 4, edge 2), ARC is
capped at 8, and the host plus qemu/virtiofsd/zram wants ~5. That is 31 of 31. This VM's
3 GiB has to come from somewhere — §1.1.

## 1. Decisions this plan needs

Each of these changes the design; nothing else here is worth arguing about first.

### 1.1 Where the 3 GiB comes from

| option | what changes | cost |
|---|---|---|
| **ARC 8 → 5 GiB** (recommended) | one line in `hosts/hyper/default.nix`, `zfs_arc_max` | media streaming is sequential; ARC's value collapses after the first pass. Reversible in one rebuild, and `arcstats` tells you if you were wrong |
| plex 8 → 6 GiB | `hosts/plex/domain.xml` | Plex transcodes get tighter; a 2 GiB cut is real if two streams transcode at once |
| observability at 2 GiB | nothing | ClickHouse + UI + Mongo in 2 GiB works with TTLs and one query at a time, but the first large time-range query will be unpleasant |
| leave it at 8 GiB ARC and overcommit | nothing | the guests swap to zram under pressure and the whole lab gets slow — this was the exact failure `1a9bbaa` fixed |

My read: ARC 5 GiB, observability 3 GiB, and re-check `free -g` and the ARC hit rate a week
later. If media scrubs get slower, put ARC back and take it from Plex instead.

### 1.2 Storage: one os zvol, or add a data zvol

| option | shape | trade-off |
|---|---|---|
| **64 GiB os zvol, data in docker named volumes** (recommended) | one zvol, `ark/vm/observability-os` | fewest steps and no uid-mismatch trap on bind mounts. All telemetry dies with the guest — which is fine, it is derived data |
| os zvol + `observability-data` zvol, bind-mounted | two zvols, `/srv/observability/{clickhouse,mongo}` | rebuilding the guest keeps history; but the images run as non-root uids and you have to `chown` the mount to whatever uid the container actually uses — a step that fails at 2 a.m. |

Deliberate deviation from the `arr` pattern (config on a zvol): arr's zvol holds SQLite
databases that cannot be recreated; this holds logs and metrics that can. Recovering from a
ClickHouse disaster here is `virsh vol-wipe` + re-run the create script.

### 1.3 Retention

Recommended: **30 days for logs, 30 days for metrics, 7 days for traces (we send none).**
ClickStack writes the TTL onto its tables when you set data retention per source; verify
with `SHOW CREATE TABLE` rather than trusting the UI, and re-check after every image bump —
a TTL that silently disappears is how a 64 GiB zvol fills up.

### 1.4 Access

Recommended: **LAN only, plain HTTP, no Caddy vhost, no WAN rule.** `edge` has no working
DNS-01 yet (it is a commented-out block in `hosts/edge/default.nix`), so an
`observability.rollenhagen.me` name today means a browser warning or an internal CA. The
HyperDX login is a real account, but an admin UI has no business on the internet for six
machines. `https://` later is one Caddy vhost plus a wildcard cert — §5.3.

## 2. The VM

| property | value | note |
|---|---|---|
| name / FQDN | `observability` / `observability.apps.rollenhagen.me` | follows `<host>.<vlan>.<domain>` |
| VLAN / address | 20 apps / `10.20.0.50` | next free address after arr `.40` |
| MAC | `52:54:00:00:20:50` | same scheme as the others |
| RAM / vCPU | 3 GiB / 2 | ClickHouse will use all the RAM it is given; the VM boundary is the cap |
| disk | `ark/vm/observability-os`, 64 GiB | ext4 root, growPartition like every guest |
| bridge | `br20` | east-west with plex/agent/arr; hyper reaches it via the UDM |
| virtiofs | none | no media involved |

Domain XML is `hosts/arr/domain.xml` minus the second disk and the `<filesystem>` device,
plus a fresh UUID. It does **not** need `<memoryBacking>` (that is only for virtiofs).

Beware one thing when copying arr's XML: `<on_poweroff>destroy</on_poweroff>` is fine, but
delete the virtiofs `<filesystem>` block *and* its memoryBacking together — leaving
`memfd`/`shared` behind works, leaving the filesystem without it does not.

## 3. ClickHouse + ClickStack layout

### 3.1 Container

```nix
virtualisation.oci-containers.containers.clickstack = {
  image = "clickhouse/clickstack-all-in-one:2.49.0";  # pinned, as of writing
  ports = [ "8080:8080" "4317:4317" "4318:4318" ];
  volumes = [
    "clickstack-db:/data/db"                       # Mongo: users, dashboards, alerts
    "clickstack-ch:/var/lib/clickhouse"
    "clickstack-ch-logs:/var/log/clickhouse-server"
  ];
  environment = {
    # set only if the UI is proxied under a name (see 5.3)
    # HYPERDX_APP_URL = "http://observability.apps.rollenhagen.me";
  };
};
```

`virtualisation.oci-containers` sets the restart policy itself; do not add
`extraOptions = [ "--restart=..." ]` on top of it.

Ports: `8080` UI, `4317/4318` OTLP gRPC/HTTP. `8123` (ClickHouse HTTP) is left unpublished;
`docker exec -it clickstack clickhouse-client` reaches the database the same way and cannot
be exposed by accident. Add `"8123:8123"` later if you want Play UI.

Sizing note: ClickHouse defaults `max_server_memory_usage` to ~90% of what it sees, which in
a 3 GiB VM means ~2.7 GiB. That is exactly what we want and it is why this belongs in a VM
rather than on the host.

### 3.2 What the split would look like, if we ever need it

Four containers (`clickhouse/clickhouse-server`, `clickhouse/clickstack-local` for the
UI+API, `clickhouse/clickstack-otel-collector`, `mongo`), a shared docker network, a
ClickHouse config file for the memory cap and a dedicated ingestion user, and a Mongo URI.
That buys: independent restarts, real CH tuning, an ingestion user separate from `default`,
and the officially-supported topology. It costs: four pinned tags instead of one, an
ordering (`depends_on` equivalent) the NixOS module does not give you, and a network
oneshot like `arr-network`. **Not now.** The trigger to switch is either "we need to keep
more than ~30 days" or "the UI and the database need to restart independently".

### 3.3 First boot, and the ingestion key

1. `virsh console observability`, log in, `passwd`, confirm `hostname -f` and `ip -br addr`.
2. Open `http://10.20.0.50:8080`, create the admin account (this lives in Mongo — it
   survives image bumps, and it is the only state here that is not in git).
3. **Team Settings → API Keys → copy the ingestion key.** Nothing can write to the stack
   without it. Commit it into `modules/constants.nix` as `otelIngestKey` (see §6.4 for why
   that is acceptable).

If the image accepts a pre-seeded key via `CLICKSTACK_API_KEY`, do that instead and skip the
browser step — verify at build time rather than assuming.

## 4. Storage, retention, and what "full" looks like

Rough arithmetic for six machines at 60 s samples: ~150 metric points per machine per
interval ≈ 1.3 M points/day, and journald text at maybe 20–80 MB/day/machine on a quiet
lab. After ClickHouse's columnar compression plus 30-day TTL that is **a few GB**, call it
3–5 GB, against a 64 GiB zvol that also holds the nix store (~14 GB today) and the container
images (~1 GB). Comfortable.

What actually fills it, in order of likelihood:

1. a service logging to journald in a loop (a crash-looping unit writes a lot of text fast);
2. a scraper accidentally configured at 1 s instead of 60 s;
3. TTL silently lost after an image bump (§1.3).

So the plan owes two cheap guards, both in §7: a disk-usage check and a row-count sanity
check, both surfaced through the same notification path as everything else.

## 5. Network, access, TLS

### 5.1 Guest firewall

```
allowedTCPPorts = [ 22 8080 4317 4318 ]   # 22 from modules/guest.nix
```

Source restriction belongs at the UDM (§5.2), not in the guest. If you *do* want it in the
guest, it has to be `networking.firewall.extraCommands` — `extraInputRules` only exists in
the nftables backend, and this repo uses the iptables default, where it is **silently
ignored**. That mistake has already bitten this repo once (`acbed40`).

### 5.2 UDM rules

- `apps` (10.20.0.0/24) → `10.20.0.50` TCP 4317, 4318 — the guests, direct over `br20`
- `10.10.10.10` (hyper) → `10.20.0.50` TCP 4317, 4318 — **routed via the UDM**, see below
- client VLAN (laptop) → `10.20.0.50` TCP 8080 — the UI
- mgmt → `10.20.0.50` TCP 22 — `scripts/deploy.sh` runs on hyper and needs this
- default deny for everything else, and **no WAN rule at all**

The second line is the one that catches people: hyper holds an address only on `vlan10`, not
on `br20`, so its telemetry crosses VLAN boundaries through the router. If inter-VLAN is
default-deny (README §1 says it is), the host's own metrics silently vanish while every
guest's arrive — the most confusing possible partial failure. Add the rule, then verify with
`curl -v telnet://10.20.0.50:4318` from hyper.

### 5.3 Later: HTTPS

Add a Caddy vhost on `edge` (`observability.rollenhagen.me` → `10.20.0.50:8080`), finish the
DNS-01 block that is already commented out there, and set `HYPERDX_APP_URL` so links in the
UI point at the public name. Until then, hit the IP:port. Not part of this build.

One thing that does belong here: **keep `observability.apps` out of the public
DigitalOcean zone** and add it only to the UDM's local resolver, the same way
`PLAN-agent.md` §1.2 treats `agent.apps`. It has an RFC1918 answer and no business being
published.

## 6. Agents: host metrics and logs from every machine

### 6.1 Shape

One shared module, `modules/otel-agent.nix`, imported by `modules/guest.nix` (so plex, edge,
agent, arr and observability get it) and by `hosts/hyper` (which does not import guest.nix).
The collector runs as a systemd service, `pkgs.opentelemetry-collector-contrib` (0.155.0 in
the current nixpkgs pin), config generated with `pkgs.writeText` so it is in the store and
cannot drift.

Identity comes from the machine's own config — `config.networking.hostName` and
`config.networking.fqdn` — so there is no per-host list to forget. That is the whole reason
for a shared module rather than five near-identical ones.

### 6.2 Config sketch

```yaml
receivers:
  hostmetrics:
    collection_interval: 60s
    root_path: /
    scrapers:
      cpu: {}
      load: {}
      memory: {}
      paging: {}
      disk:
        exclude:
          devices: ["^loop[0-9]+$", "^zram[0-9]+$", "^dm-[0-9]+$"]
      filesystem:
        exclude_fs_types:
          fs_types: [autofs, binfmt_misc, cgroup2, configfs, debugfs, devpts,
                     devtmpfs, fusectl, hugetlbfs, mqueue, nsfs, overlay, proc,
                     pstore, rpc_pipefs, securityfs, squashfs, sysfs, tracefs]
          match_type: strict
        exclude_mount_points:
          mount_points: ["/nix/store", "/nix/store/.*", "/run/.*", "/var/lib/docker/.*"]
          match_type: regexp
      network:
        exclude:
          interfaces: ["^lo$", "^veth.*", "^br-[0-9a-f]+$", "^docker0$"]
      processes: {}
  journald:
    directory: /var/log/journal
    priority: info
    start_at: end

processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: 96
  batch:
    timeout: 10s
    send_batch_size: 2048
  resource:
    attributes:
      - { key: host.name,  value: "<fqdn>",               action: upsert }
      - { key: service.namespace, value: "homelab",        action: upsert }
      - { key: deployment.environment, value: "prod",      action: upsert }

exporters:
  otlphttp/clickstack:
    endpoint: http://10.20.0.50:4318
    compression: gzip
    headers:
      authorization: "<ingest key>"
    timeout: 10s
    retry_on_failure: { enabled: true, initial_interval: 5s, max_elapsed_time: 300s }
    sending_queue: { enabled: true, num_consumers: 4, queue_size: 5000 }

service:
  telemetry:
    metrics: { address: 127.0.0.1:8888 }
  pipelines:
    metrics: { receivers: [hostmetrics], processors: [memory_limiter, resource, batch], exporters: [otlphttp/clickstack] }
    logs:    { receivers: [journald],    processors: [memory_limiter, resource, batch], exporters: [otlphttp/clickstack] }
```

Exclusions above are the ones that matter for cardinality: without them zram, loop devices,
per-container veths and the nix store bind-mounts each add series that nobody will ever
chart. `service.name` is set by the ClickStack schema from the pipeline, so leave it out of
the resource processor or the UI will show `hostmetrics` as a resource and confuse the
source detection.

### 6.3 NixOS plumbing

There is no NixOS module for the collector (no `services.opentelemetry-collector`), so it is
a plain systemd unit:

```nix
systemd.services.otel-agent = {
  wantedBy = [ "multi-user.target" ];
  after = [ "network-online.target" ];
  wants = [ "network-online.target" ];
  path = [ pkgs.systemd pkgs.coreutils ];   # the journald receiver shells out to journalctl
  serviceConfig = {
    ExecStart = "${pkgs.opentelemetry-collector-contrib}/bin/otelcol-contrib --config=${configFile}";
    DynamicUser = true;
    SupplementaryGroups = [ "systemd-journal" ];  # without it: permission denied on /var/log/journal
    Restart = "always";
    RestartSec = 10;
    StateDirectory = "otel-agent";
    NoNewPrivileges = true;
    ProtectSystem = "strict";   # + ReadOnlyPaths for /proc/, /sys/, /var/log/journal
  };
};
```

No firewall change: the agent only makes outbound connections.

Three sharp edges, all of which produce a silent failure rather than an error:

- `DynamicUser` plus no `systemd-journal` group membership: the service starts, logs nothing,
  and the logs pipeline is simply empty. Check `journalctl -u otel-agent` for
  `permission denied` and `systemctl show otel-agent -p SupplementaryGroups`.
- `journalctl` not in the unit's `PATH`: the journald receiver fails per-scrape, and the
  metrics pipeline keeps working — so the box looks half-alive.
- hyper has no `br20` address (§5.2): reachability must be tested from the machine itself,
  not from a guest.

### 6.4 The ingestion key in git

`modules/constants.nix` already holds SSH public keys, addresses and the domain. The
ingestion key is in the same class: it can only write telemetry into a ClickHouse on the
LAN that is reachable from three subnets, and it cannot read, administer, or escape into
another system. Committing it keeps the module declarative and the deploy one step.

The alternative — `sops-nix` or a per-host `/etc/otel-agent.env` — is more correct for a
real secret and is genuinely overkill here. If you would rather not have it in git, say so
and the module reads `EnvironmentFile = /run/secrets/otel-agent.env` instead; it is a
five-line difference, not a redesign.

Note the key *is* world-readable in the nix store, so do not reuse it as anything else.

## 7. How you find out this box is down

This is the single most important section and the easiest to skip: **the machine that
reports failures cannot report its own.** Today the lab has no notification path at all
(`TODO.md` §0 leaves ntfy vs healthchecks.io undecided), which means an observability VM
that dies is indistinguishable from a quiet lab.

Three cheap layers, in the order I would build them:

1. **Dead-man switch from inside the VM.** A systemd timer curls a healthchecks.io (or
   equivalent) ping every 5 minutes. The VM dying stops the ping, and *that* is the alert.
   This is the only mechanism that detects total loss, and it is one `curl`.
2. **A check from a machine that is not this one.** A timer on `agent` (already running and
   already has network reach) curls `http://10.20.0.50:8080/` and pushes ntfy on failure.
   Catches "container down but VM up", which the dead-man switch cannot distinguish from
   "all fine".
3. **In-product alerting** for what the stack is *for*: disk usage on the ClickHouse volume,
   `system.parts` growth, and a "no data received from <host> in 10 minutes" query. HyperDX
   alerts need a webhook or SMTP; a webhook to ntfy is the one that fits this lab.

Until at least layer 1 exists, treat this VM as best-effort and say so when you rely on it.

## 8. Updates and recovery

- **Bump the image tag as a commit of its own**, then `scripts/deploy.sh observability`.
  Before the restart: `sudo zfs snapshot ark/vm/observability-os@pre-clickstack-2.50.0`.
  ClickHouse migrations are forward-only; the snapshot is the undo, and it works here
  because this VM mounts no virtiofs (that limitation is on libvirt *domain* snapshots, not
  on `zfs snapshot` of the zvol — arr is the one that cannot take a whole-VM snapshot).
- **Rebuild** = `scripts/create-observability-vm.sh` with `FORCE=1`, then re-create the
  account and key. Twenty minutes, and the reason §1.2 accepts losing history.
- **Retention/TTL verification** after every bump: `SHOW CREATE TABLE otel_logs` and
  `SELECT sum(bytes_on_disk) FROM system.parts` (§1.3).

## 9. Repository changes

| file | change |
|---|---|
| `modules/constants.nix` | `observability = { address = "10.20.0.50"; ... }` in `net`, plus `otelIngestKey`; update the VLAN comment block |
| `modules/otel-agent.nix` | **new** — the collector unit + config, §6 |
| `modules/guest.nix` | import `./otel-agent.nix` |
| `hosts/hyper/default.nix` | import `../../modules/otel-agent.nix` |
| `hosts/observability/default.nix` | **new** — hostname, address, firewall, the container, §3 |
| `hosts/observability/domain.xml` | **new** — arr's XML minus disk 2 and virtiofs, UUID `3f6b1c74-9d2e-4a51-b0c7-8e1a5d2f9b64`, MAC `…:20:50`, 3 GiB, 2 vCPU |
| `flake.nix` | `observability = mkGuest "observability" true;` + `observability-image` |
| `hosts/hyper/default.nix` | a `virsh define`/`autostart` line for the new domain |
| `scripts/create-observability-vm.sh` | **new** — `create-agent-vm.sh` with the names changed |
| `scripts/deploy.sh` | add `observability` to both `case` lists |
| `README.md` | index this plan; add the row to the DNS table and the UDM rule list |
| `hosts/hyper/default.nix` | ARC 8 → 5 GiB if §1.1 goes that way |

`git add` the two new `hosts/observability/*` files before evaluating — a flake in a git
repo cannot see untracked files, and the error (`path ... does not exist`) looks like a typo.

## 10. Build order

| # | step | ~time | check |
|---|---|---|---|
| M1 | Decisions in §1 | — | this file's §1 is filled in |
| M2 | Constants, domain XML, guest config, flake wiring, ARC trim | 1 h | `nix eval .#nixosConfigurations.observability.config.system.build.toplevel.drvPath` and the same for `hyper` |
| M3 | `nix build .#observability-image` | 20 m | image builds (a toplevel eval does not prove the image builder or growPartition) |
| M4 | Create the zvol, write the image, define, start | 15 m | `virsh list` shows it; `virsh console` login |
| M5 | Container up, account created, ingestion key in `constants.nix` | 20 m | UI reachable on `:8080`, ClickHouse answering |
| M6 | `otel-agent` on all six machines | 45 m | each machine's `system.cpu.utilization` appears with the right `host.name` |
| M7 | UDM rules, retention, notifications | 30 m | §7 layer 1 firing into a phone |
| M8 | One dashboard you actually care about (disk free per host, per-VM memory pressure) | 1 h | a chart that would have caught the `1a9bbaa` memory problem |

M6 before M7 on purpose: telemetry flowing with no alerting is recoverable; alerting
configured against nothing is untested.

## 11. Assumptions to confirm

1. **Free space on `ark`** — 64 GiB plus snapshot room. Ask for `zfs list -o space ark`
   before M4; do not assume.
2. **hyper's RAM** is 32 GiB as `PLAN-agent.md` §1.4 records. If it grew, §1.1 changes.
3. **The client VLAN** the laptop sits on, for the UI rule in §5.2 — it is not in
   `modules/constants.nix` today.
4. **Whether docker container logs from `arr` matter.** They are `json-file` on arr, not
   journald, so they reach nothing under this plan. Ingesting them means a second filelog
   receiver on arr only; one more pipeline, worth doing if *arr breakage is a thing you want
   in the same search box.
5. **Retention windows** (§1.3) — 30 days is a guess at "enough history to answer a
   question", not a measurement.
6. **Hybrid option:** do you want Grafana over this same ClickHouse instead of HyperDX
   dashboards? Cheap to add later (one more container, same database), not free to add now.
