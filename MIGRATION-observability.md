# MIGRATION — standing up the observability VM

Executable, in order, with a check you can see after each step. The design and the reasoning
live in `PLAN-observability.md`; this file is just "do this, then look at that".

Everything runs **on hyper**, from a checkout of this repo (`~/home-server`), as `jim`.
Only one step needs a browser (the ClickStack account) and one needs a console (`virsh
console`).

---

## Preconditions

- [ ] The branch with this work is pushed and pulled onto hyper: `cd ~/home-server && git pull`
      — `hosts/observability/` and `modules/otel-agent.nix` must exist.
- [ ] **UDM rules** (Settings → Firewall), added now because step 6 depends on the second one:
      - `10.10.10.10` (hyper) → `10.20.0.50` TCP **4317, 4318** — the host's own telemetry
      - `10.10.10.10` (hyper) → `10.20.0.50` TCP **22** — `scripts/deploy.sh` runs on hyper
      - nothing from the WAN, ever
- [ ] Space: `sudo zfs list -o space ark` — 96 GiB of new zvols; 15 T free as of writing.
- [ ] You know that nothing here is a backup. ClickStack's Mongo holds your dashboards and
      account; the rest is derived data.

---

## 1. Deploy hyper — this also defines the new domain

    cd ~/home-server
    sudo nixos-rebuild switch --flake .#hyper

Check:

    virsh list --all | grep observability      # "shut off", defined by libvirt-domains
    systemctl status otel-agent                # active (running)
    journalctl -u otel-agent -n 20 | grep -i error
      # 401 / no-route is EXPECTED here: the ingest key is still a placeholder and the
      # VM does not exist yet. Anything else is a real problem.

---

## 2. Create the disks and the image, and start it

    sudo scripts/create-observability-vm.sh

That creates `ark/vm/observability-os` (32 G, sparse), `ark/vm/observability-data` (64 G,
sparse), formats the data volume with the ext4 label **`obs-data`** (16-byte limit — see the
note below), builds
`.#observability-image`, converts the qcow2 straight into the os zvol, and starts the domain.
It refuses to touch a data zvol that already has a filesystem, so a re-run is safe.

Check:

    virsh list | grep observability            # running
    sudo zfs list -t volume -o name,volsize ark/vm
    ls -l /tmp/observability-image/*.qcow2

---

## 3. First boot and the data mount

    virsh console observability        # login jim / changeme, then `passwd`

Inside (leave the console with `Ctrl-]`):

    hostname -f                        # observability.apps.rollenhagen.me
    ip -br addr                        # eth0 = 10.20.0.50/24
    df -h /srv/observability           # 64G, mounted — NOT a directory on /
    systemctl status docker-clickstack

If `/srv/observability` is missing, the label is wrong: `blkid /dev/vdb` should say
`LABEL="obs-data"`.

**The 16-byte label trap.** ext4 labels are capped at 16 bytes and `mkfs.ext4` truncates
silently past that — an 18-character `observability-data` becomes `observability-da`, the
guest's `by-label` mount never resolves, and the boot sits on "A start job is running for
/dev/disk/by-label/…" until it times out. The fix is `e2label /dev/zvol/ark/vm/observability-data
obs-data`, no reformat needed. `plex-config` (11) and `arr-config` (10) are under the limit;
only this one was not.

---

## 4. The container, and the uid question

    docker ps                                  # clickstack Up
    docker logs clickstack | grep -iE "error|denied|cannot" | head
    docker exec -it clickstack clickhouse-client --query "select version()"

If ClickHouse is looping on `Cannot create directory` or mongo exits immediately, the bind
mounts are owned by the wrong uid. Measure, do not guess:

    docker exec clickstack stat -c '%u:%g %n' /var/lib/clickhouse /data/db

then correct `clickhouseUid`/`mongoUid` in `hosts/observability/default.nix`, commit, and
`sudo scripts/deploy.sh observability`. The perms oneshot re-applies on boot, so also
`systemctl restart observability-data-perms` once to fix the current tree.

---

## 5. Account, then the ingestion key

From your laptop: **http://10.20.0.50:8080** → create the account (it is stored in Mongo on
the data zvol, so it survives image bumps and rebuilds).

Then **Team Settings → API Keys → copy the ingestion API key**, and put it in
`modules/constants.nix`:

    otelIngestKey = "<paste>";

Commit that change. Until it is replaced, every agent gets 401s and the UI stays empty —
that is deliberate, so the failure is loud.

---

## 6. Deploy everything, so the agents pick up the key

    for h in hyper plex edge agent arr observability; do
      sudo scripts/deploy.sh "$h"
    done

`hyper` is a local switch; the rest go over ssh by FQDN. Check one guest directly:

    ssh jim@plex.apps.rollenhagen.me systemctl status otel-agent

---

## 7. Prove the data landed

In the UI:

- **Logs**: search `host.name:*` — expect **six** distinct hosts: `hyper.mgmt`,
  `plex.apps`, `edge`, `agent.apps`, `arr.apps`, `observability.apps`.
- **Metrics**: chart `system.cpu.utilization` grouped by `host.name`.
- **arr's containers**: search `container.name: sonarr` — this is the one that proves the
  journald field mapping (§6.5 of the plan).

Five hosts and no `hyper.mgmt` is not a collector bug — it is the missing UDM rule from the
preconditions. The host has no `br20` address, so its telemetry is the only traffic that
routes through the router.

---

## 8. Retention

Nothing to set: 30 days is ClickStack's built-in default (`HYPERDX_OTEL_EXPORTER_TABLES_TTL`
defaults to `720h`), and there is **no retention control in the UI** — TTL is per-table. Just
confirm it is really there:

    docker exec -it clickstack clickhouse-client --query "SHOW CREATE TABLE default.otel_logs" | grep -o "TTL[^,]*"
    docker exec -it clickstack clickhouse-client --query \
      "select table, sum(bytes_on_disk) from system.parts where active group by table order by table"

To change it later, use the documented DDL route — the TTL column differs per table, so copy
it out of `SHOW CREATE TABLE` rather than guessing:

    ALTER TABLE default.otel_logs MODIFY TTL TimestampTime + toIntervalDay(30);

Setting `HYPERDX_OTEL_EXPORTER_TABLES_TTL` on the container only affects tables the collector
creates from scratch; existing tables need `HYPERDX_OTEL_EXPORTER_RECONCILE_TABLE_TTL=true` or
the DDL above. Re-check after every image bump: a TTL that silently disappears is how the data
zvol fills up.

---

## 9. So you find out when this box dies

Not optional, and not covered by anything above — the machine that reports failures cannot
report its own:

- a systemd timer **inside** this VM pinging healthchecks.io (or ntfy) every 5 minutes: the
  VM dying stops the ping, and that is the alert;
- a timer on `agent` curling `http://10.20.0.50:8080/` and pushing ntfy on failure, which
  catches "container down, VM up".

`TODO.md` §0 still has the lab-wide alerting decision open; this is a good first customer for
it.

---

## After it is up

    sudo scripts/deploy.sh observability      # normal config change
    sudo zfs snapshot ark/vm/observability-os@pre-clickstack-<version>
                                              # BEFORE bumping the image tag (§8 of the plan)

Rebuild the OS without losing history:

    sudo FORCE=1 scripts/create-observability-vm.sh

The data zvol is untouched by that; the only thing that does not survive is anything on `/`.
