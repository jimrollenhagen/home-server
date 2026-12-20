# PLAN — observability VM (ClickHouse + ClickStack) and host telemetry from every machine

Status: decisions all settled (§11), configs not written yet. Written against the repo state
at `c303560` (hyper + plex/edge/agent/arr).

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
   not in the UI. Decided: **no Grafana for now**, evaluate ClickStack as-is first.

Also, plainly: **memory is the binding constraint on this box, not CPU or disk.** hyper is
32 GiB, and after `1a9bbaa` the guests hold 18 GiB (plex 8, arr 4, agent 4, edge 2), ARC is
capped at 8, and the host plus qemu/virtiofsd/zram wants ~5. That is 31 of 31. This VM's
3 GiB has to come from somewhere — §1.1.

## 1. Decisions this plan needs

Each of these changes the design; nothing else here is worth arguing about first.

### 1.1 Where the 3 GiB comes from — decided: plex 8 → 6 and arr 4 → 2 GiB

`hosts/plex/domain.xml` `<memory>` and `<currentMemory>` go to 6, `hosts/arr/domain.xml`'s go
to 2, and `hosts/hyper/default.nix`'s ARC comment is updated to match the new budget.

| | was | now |
|---|---|---|
| plex | 8 | **6** |
| arr | 4 | **2** |
| agent | 4 | 4 |
| edge | 2 | 2 |
| observability | — | **3** |
| guests total | 18 | 17 |
| ARC cap | 8 | 8 |
| host + qemu/virtiofsd/zram | ~5 | ~5 |
| **out of 32** | 31 | **30** |

State it plainly: taking the 3 GiB from both guests rather than from Plex alone nets −1 GiB
against the pre-observability box, so the lab ends up with 2 GiB of slack where it previously
had one. That slack is the point — it is what absorbs zram filling, a qemu/virtiofsd spike or
a rebuild without the kernel starting to swap guest pages out. `1a9bbaa` was the box learning
that lesson once.

Two costs taken, both small and both reversible: Plex transcodes (6 GiB is comfortable for
one or two concurrent streams, tight for three, and Jim runs at most two) and `arr` (2 GiB
for the four small services and docker's overhead — `PLAN-arr.md` §1.4 already named it as
the guest to shrink, since it idles 23 hours a day and peaks at a transmission recheck). If
either bites, raise the guest and drop the ARC to 7 in the same rebuild.

Still worth watching rather than asserting: after the first full day, `free -g` showing zram
filling and a rising `pgmajfault`/PSI `memory full` average means the 2 GiB slack was not
enough. The alternative to that watcher is the overcommit this lab already paid for once.

### 1.2 Storage — decided: a dedicated data zvol

```
ark/vm/observability-os      32 G   ext4 root, written from the qcow2 image
ark/vm/observability-data    64 G   ext4, mounted in the guest at /srv/observability
```

`/srv/observability/clickhouse` and `/srv/observability/mongo` are bind-mounted into the
container, so a guest rebuild re-images the root and leaves history in place.

This is the `arr` pattern and it buys the same thing: the OS becomes disposable. It costs one
extra step that the docker-volume version did not have — **bind mounts do not inherit the
image's ownership**, and `docker run` will not fix it for you. The images run their processes
as non-root uids, so a root-owned, `0755` directory produces a ClickHouse that starts and then
dies on `Cannot create directory` (or a Mongo that exits immediately). Do not guess the uid:
start it once, read it, then pin it (§3.3).

The honest caveat: the telemetry in there is derived data. Persisting it across a rebuild is
convenience — you keep your dashboards and your last 30 days — not protection. Nothing in
this VM needs a backup, and it should not creep onto the disk-backup decision in `TODO.md`.

### 1.3 Retention — decided: 30 days for logs and metrics

**30 days for logs, 30 days for metrics**, no traces (we send none). Revisit after a month of
real volume.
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
| disks | `ark/vm/observability-os` 32 GiB + `ark/vm/observability-data` 64 GiB | os holds the nix store and docker layers; data (`/dev/vdb`) holds `/srv/observability` |
| bridge | `br20` | east-west with plex/agent/arr; hyper reaches it via the UDM |
| virtiofs | none | no media involved |

Domain XML is `hosts/arr/domain.xml`: same two-disk shape (`vda` os, `vdb` data), minus the
virtiofs `<filesystem>` device and its `<memoryBacking>` block, plus a fresh UUID.

Beware one thing when copying arr's XML: delete the virtiofs `<filesystem>` block *and* the
`<memoryBacking>` with it. `memfd`/`shared` is harmless on its own, but a filesystem device
without it is the standard "domain refuses to start" failure — and this VM has no filesystem
device, so neither belongs.

## 3. ClickHouse + ClickStack layout

### 3.1 Container

```nix
virtualisation.oci-containers.containers.clickstack = {
  image = "clickhouse/clickstack-all-in-one:2.49.0";  # pinned, as of writing
  ports = [ "8080:8080" "4317:4317" "4318:4318" ];
  volumes = [
    "/srv/observability/mongo:/data/db"                       # users, dashboards, alerts
    "/srv/observability/clickhouse:/var/lib/clickhouse"
    "/srv/observability/clickhouse-logs:/var/log/clickhouse-server"
  ];
  # must not start before the data zvol is mounted, and must not start as root-owned-dirs
  unitConfig.RequiresMountsFor = [ "/srv/observability" ];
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

`RequiresMountsFor` is not decoration. Without it the container can start before `/srv/observability`
is up, ClickHouse writes into the **root filesystem** at that path, and you find out when the
32 GiB root fills and the guest wedges. `/srv/observability` is a plain device mount, not an
automount, so `RequiresMountsFor` forces it at boot — unlike arr's `/media`, which is an
automount and deliberately is not forced.

### 3.2 What the split would look like, if we ever need it

Four containers (`clickhouse/clickhouse-server`, `clickhouse/clickstack-local` for the
UI+API, `clickhouse/clickstack-otel-collector`, `mongo`), a shared docker network, a
ClickHouse config file for the memory cap and a dedicated ingestion user, and a Mongo URI.
That buys: independent restarts, real CH tuning, an ingestion user separate from `default`,
and the officially-supported topology. It costs: four pinned tags instead of one, an
ordering (`depends_on` equivalent) the NixOS module does not give you, and a network
oneshot like `arr-network`. **Not now.** The trigger to switch is either "we need to keep
more than ~30 days" or "the UI and the database need to restart independently".

### 3.3 The data mount (guest side)

```nix
fileSystems."/srv/observability" = {
  device = "/dev/disk/by-label/observability-data";
  fsType = "ext4";
  options = [ "noatime" ];
};
```

Formatted once on the host with `mkfs.ext4 -L observability-data /dev/zvol/ark/vm/observability-data`,
the same way `arr-config` is. `noatime` because ClickHouse reads its parts constantly and
atime updates on that volume are pure write amplification.

### 3.4 Ownership, then the ingestion key

Bind mounts do not inherit ownership from the image, so this comes before the UI will work:

0. Start the container once and read what it actually wants:
   ```
   docker exec clickstack stat -c '%u:%g %n' /var/lib/clickhouse /data/db
   docker logs clickstack | grep -iE 'permission|denied|cannot' | head
   ```
1. Pin that uid/gid with a oneshot, so it is declarative and re-applies after a rebuild:
   ```nix
   systemd.services.observability-data-perms = {
     wantedBy = [ "multi-user.target" ];
     before = [ "docker-clickstack.service" ];
     unitConfig.RequiresMountsFor = [ "/srv/observability" ];
     serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
     script = ''
       chown -R 101:101 /srv/observability/clickhouse /srv/observability/clickhouse-logs
       chown -R 999:999 /srv/observability/mongo
     '';
   };
   ```
   **Those numbers are placeholders.** Replace them with what step 0 printed — the ClickHouse
   image's uid is 101 in some builds and different in others, and Mongo's is 999 or 998
   depending on the base image. A guessed uid here looks exactly like a broken container.
2. `virsh console observability`, log in, `passwd`, confirm `hostname -f` and `ip -br addr`.
3. Open `http://10.20.0.50:8080`, create the admin account (this lives in Mongo on the data
   zvol — it survives image bumps and guest rebuilds, and it is the only state here that is
   not in git).
4. **Team Settings → API Keys → copy the ingestion key.** Nothing can write to the stack
   without it. Commit it into `modules/constants.nix` as `otelIngestKey` (see §6.4 for why
   that is acceptable).

If the image accepts a pre-seeded key via `CLICKSTACK_API_KEY`, do that instead and skip the
browser step — verify at build time rather than assuming.

## 4. Storage, retention, and what "full" looks like

Rough arithmetic for six machines at 60 s samples: ~150 metric points per machine per
interval ≈ 1.3 M points/day, and journald text at maybe 20–80 MB/day/machine on a quiet
lab. After ClickHouse's columnar compression plus 30-day TTL that is **a few GB**, call it
3–5 GB, against a dedicated 64 GiB data zvol. The 32 GiB root carries the nix store (~14 GB
today), the container image (~1 GB) and nothing that grows. Comfortable in both.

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

Two rules are genuinely new; the UI needs nothing, because the client VLAN can already reach
the apps VLAN (confirmed — so the browser path to `:8080` exists today):

- `10.10.10.10` (hyper) → `10.20.0.50` TCP 4317, 4318 — **routed via the UDM**, see below
- `10.10.10.10` (hyper) → `10.20.0.50` TCP 22 — `scripts/deploy.sh` runs on hyper
- the guests on `br20` need nothing: same L2 segment, no router in the path
- **no WAN rule at all**

The hyper → 4317/4318 rule is the one that catches people: hyper holds an address only on `vlan10`, not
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

### 6.5 The *arr containers' logs — in scope

Today the four containers on `arr` use docker's default `json-file` driver, so their output
goes to `/var/lib/docker/containers/<id>/<id>-json.log` and reaches no collector. That is the
one set of logs most likely to explain a broken lab, so it is included.

**Do not point a `filelog` receiver at those json files.** The better move is one option per
container — switch the log driver to journald:

```nix
# hosts/arr/default.nix, inside each of the four containers
log-driver = "journald";
```

(`log-driver` is a real `virtualisation.oci-containers.containers.<name>` option — verified by
evaluating the module's option tree, not assumed.) Why this and not `filelog`:

- docker's journald driver stamps `CONTAINER_NAME`, `CONTAINER_ID` and `IMAGE_NAME` onto every
  entry, so sonarr/radarr/transmission/overseerr are distinguishable **without** parsing a
  path or maintaining an id→name table;
- it reuses the journald receiver already going in for every other machine — no second
  pipeline, no second config file, no `container` operator;
- it stops the json files from growing on arr's 64 GiB root, which they currently do forever
  until `docker` is told to rotate.

Three sharp edges:

1. **Docker recreates the containers to change the driver**, and their existing json-file logs
   are discarded in the process. Losing arr's historical container output is fine; losing it
   *silently* is not, so land this as its own commit with a `docker logs` note in the message.
2. **journald rate-limits.** Default `RateLimitBurst=10000` per 30 s is plenty here, but a
   crash-looping container with a stack trace per iteration can be dropped — and it is
   dropped with a "Suppressed N messages" line rather than an error. If that ever happens,
   raise `services.journald.rateLimitBurst` on `arr` only, and remember that arr's journal
   lives on its own 64 GiB root.
3. **The journald receiver does not export docker's fields by default.** It needs the extra
   attributes passed through and mapped, or every container log arrives as an unattributed
   line:
   ```yaml
   receivers:
     journald:
       all: true            # export every journal field, not just the mapped ones
   processors:
     attributes/containers:
       actions:
         - { key: container.name,  from_attribute: CONTAINER_NAME, action: upsert }
         - { key: container.image, from_attribute: IMAGE_NAME,    action: upsert }
   ```
   Verify with a search for `container.name: sonarr` in the UI, not by trusting the config.

Order of work: prove the metrics pipeline first (M6), then flip arr's log driver (M6b). A
broken log driver on arr blinds you exactly when you are debugging arr, so it should not ride
along with the first telemetry change.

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
- **Rebuild** = `scripts/create-observability-vm.sh` with `FORCE=1` — it re-images `vda`
  only and refuses to touch a `vdb` that already holds a filesystem, exactly like the arr
  script. History, the admin account and the ingestion key survive; that is the whole point
  of §1.2.
- **Recover ClickHouse** without losing the UI: `virsh destroy observability`, then mount
  the data zvol on the host and move `clickhouse/` aside; the container recreates its
  databases on next start while `mongo/` keeps your dashboards. Restoring one without the
  other is the trick worth knowing, and it is only possible because the two live in separate
  directories on the same volume.
- **Retention/TTL verification** after every bump: `SHOW CREATE TABLE otel_logs` and
  `SELECT sum(bytes_on_disk) FROM system.parts` (§1.3).

## 9. Repository changes

| file | change |
|---|---|
| `modules/constants.nix` | `observability = { address = "10.20.0.50"; ... }` in `net`, plus `otelIngestKey`; update the VLAN comment block |
| `modules/otel-agent.nix` | **new** — the collector unit + config, §6 |
| `modules/guest.nix` | import `./otel-agent.nix` |
| `hosts/hyper/default.nix` | import `../../modules/otel-agent.nix` |
| `hosts/observability/default.nix` | **new** — hostname, address, firewall, data mount, perms oneshot, the container, §3 |
| `hosts/observability/domain.xml` | **new** — arr's XML with both disks, minus virtiofs and `<memoryBacking>`, UUID `3f6b1c74-9d2e-4a51-b0c7-8e1a5d2f9b64`, MAC `…:20:50`, 3 GiB, 2 vCPU |
| `hosts/plex/domain.xml` | `<memory>`/`<currentMemory>` 8 → 6 GiB (§1.1) |
| `hosts/arr/default.nix` | `log-driver = "journald"` on all four containers (§6.5) |
| `flake.nix` | `observability = mkGuest "observability" true;` + `observability-image` |
| `hosts/hyper/default.nix` | a `virsh define`/`autostart` line for the new domain; update the ARC comment's RAM budget to the new guest total |
| `scripts/create-observability-vm.sh` | **new** — `create-agent-vm.sh` with the names changed, plus creating and `mkfs`-ing the data zvol |
| `scripts/deploy.sh` | add `observability` to both `case` lists |
| `README.md` | index this plan; add the row to the DNS table and the UDM rule list |

`git add` the two new `hosts/observability/*` files before evaluating — a flake in a git
repo cannot see untracked files, and the error (`path ... does not exist`) looks like a typo.

## 10. Build order

| # | step | ~time | check |
|---|---|---|---|
| M1 | Decisions in §1 | — | §1.1 and §1.2 are settled |
| M2 | Constants, domain XML, guest config, data mount, flake wiring, plex 6 GiB | 1 h | `nix eval .#nixosConfigurations.observability.config.system.build.toplevel.drvPath`, and the same for `hyper` and `plex` |
| M3 | `nix build .#observability-image` | 20 m | image builds (a toplevel eval does not prove the image builder or growPartition) |
| M4 | Two zvols, `mkfs` the data one, write the image, define, start | 20 m | `virsh list` shows it; `virsh console` login; `df -h /srv/observability` shows 64 G |
| M5 | Container up, uid measured and pinned, account created, ingestion key in `constants.nix` | 30 m | UI reachable on `:8080`, ClickHouse answering, `/srv/observability` owned by the container's uid |
| M6 | `otel-agent` on all six machines | 45 m | each machine's `system.cpu.utilization` appears with the right `host.name` |
| M6b | arr's four containers onto the journald log driver | 15 m | search `container.name: sonarr` returns lines; `docker logs` still works |
| M7 | UDM rules, retention, notifications | 30 m | §7 layer 1 firing into a phone |
| M8 | One dashboard you actually care about (disk free per host, per-VM memory pressure) | 1 h | a chart that would have caught the `1a9bbaa` memory problem |

M6 before M7 on purpose: telemetry flowing with no alerting is recoverable; alerting
configured against nothing is untested.

## 11. Assumptions to confirm

Every question this plan opened is now answered, and none of the answers changed the design
beyond the sections noted:

- **RAM:** from Plex, 8 → 6 GiB (§1.1). The box then sits exactly at 32 of 32; ARC 8 → 7 is
  the one-line hedge if zram starts filling.
- **Storage:** data on its own zvol, `ark/vm/observability-data`, 64 GiB (§1.2).
- **Space:** `zfs list -o space ark` on hyper says 15.4 T available, 5.59 T used — 96 GiB of
  new zvols is a rounding error. No constraint.
- **arr logs:** in scope, via the journald log driver rather than a filelog receiver (§6.5).
- **Retention:** 30 days logs and metrics (§1.3).
- **Dashboards:** ClickStack/HyperDX only, no Grafana (§0).
- **Firewall:** the client VLAN already reaches the apps VLAN, so the UI needs no new rule —
  only hyper → observability for 4318 and 22 (§5.2).

The one assumption still standing, stated so it can be overridden: **the ingestion key goes
into `modules/constants.nix`** (§6.4). Say otherwise and it moves to an `EnvironmentFile`.
