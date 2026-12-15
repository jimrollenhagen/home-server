# PLAN — arr VM: the \*arr stack, one container per service

Status: **config written and evaluated; nothing has been run against the lab.** `arr` is in
the flake, `nix build .#nixosConfigurations.arr.config.system.build.toplevel` succeeds, and
the generated `docker run` command is inspected in §3.3. The zvols, the image write, the
dispatch of the old stack's state and the virtiofs write permissions are all on-install
steps (§4) and have not been exercised.

## 0. What this adds

A 4 GiB NixOS guest on `hyper` named `arr`, VLAN 20 (apps), `10.20.0.40`, running
transmission, sonarr, radarr and overseerr as four docker containers — one systemd unit
each, declared in Nix (`virtualisation.oci-containers`), no compose file at runtime.

It mounts two different kinds of storage, and the split is the whole design:

| What | Mechanism | Mount | Why |
|---|---|---|---|
| the library (`/srv/ark/ephemeral/media`) | virtiofs, **rw** | `/media` | records land in it; already on ZFS, so snapshots protect it |
| service state (`…/transmission`, `sonarr`, `radarr`, `overseerr`) | **zvol** `ark/vm/arr-config`, ext4 | `/srv/config` | SQLite + transmission resume state on a real block device |

## 1. Decisions, and the trade-off in each

### 1.1 Config moves onto a zvol instead of being mounted from `ark`

The obvious reading of "some might be in ark and you can just mount those in" is a second
virtiofs export of `/srv/ark/ephemeral/{transmission,sonarr,radarr,overseerr}`. That is one
`<filesystem>` device and zero copying, and it is what plex does for media.

It is also the one thing that quietly corrupts these services. sonarr, radarr and overseerr
keep their entire state in SQLite, and transmission keeps resume data in files it rewrites
constantly; SQLite over a FUSE-backed filesystem has no reliable locking and no reliable
fsync. The failure mode is not "it doesn't start" — it starts, works for a week, and then
the database is half-written. Same reasoning that put plex's DB on `/dev/disk/by-label/plex-config`
rather than in its virtiofs mount.

So: `zfs create -V 32G ark/vm/arr-config` + ext4 + a one-time rsync of the four directories
into it (§4). Cost is a copy and up to 32 GB of duplicate state for as long as the old
directories are kept; the old directories stay untouched, which is the rollback.

The alternative if you want zero copying: export `/srv/ark/ephemeral` over **NFS** from
`hyper` and mount it in the guest. One authority, real locks, no uid games — it works, and
it costs an NFS server on the host plus a firewall rule. Not worth it for four directories
that change layout once.

### 1.2 No reverse proxy, no SSO — ports on VLAN 20 only

The old stack fronted everything with traefik + authentik on `*.home.jroll.io`. The new lab
has Caddy on `edge`, no authentik at all, and one exposed service (plex). Adding an
authentik deployment to get SSO on sonarr is a bigger change than this VM, and it is not
what was asked for.

So the containers publish ports directly (8989, 7878, 5055, 9091) and you reach them at
`http://10.20.0.40:<port>` from the apps VLAN or the client LAN. Docker-published ports
bypass the NixOS firewall, so this needs no firewall edits — it *does* mean these four are
reachable from anywhere that can route to VLAN 20.

When you want names and TLS, add `virtualHosts` to `hosts/edge/default.nix` (four
`reverse_proxy 10.20.0.40:<port>` blocks) plus a router rule `10.30.0.0/24 → 10.20.0.40` on
the ports used. Say so and it is a five-line change. Auth is the part that needs its own
plan.

### 1.3 Old image versions, deliberately

`linuxserver/sonarr:version-4.0.2.1183`, `radarr:version-5.3.6.8612`, `transmission:4.0.5`
— the exact tags the old compose file pinned — and `sctx/overseerr:latest`, which is what
it pinned. An \*arr image newer than the one that wrote the database migrates the schema
forward on first start and cannot go back. Bringing the data up on the versions that wrote
it, then bumping as a separate commit after it is confirmed working, is the only order that
leaves a rollback.

### 1.4 4 GiB / 2 vCPU, and it is the box to shrink

Idle for 23 hours a day; the peak is a transmission recheck. 4 GiB is enough for four small
services and docker's overhead. If the host turns out to be 16 GiB (8 plex + 8 agent + 2
edge + 4 arr = 22 GiB already promised), this is the guest to cut to 2 GiB, and `agent` is
the other candidate.

### 1.5 `arr` on its own guest, not added to `plex`

Separate blast radius, separate reboot, and — the load-bearing reason — plex mounts the
library **read-only**. One guest cannot hold both a read-only mount of the library and a
read-write one at the same path, and handing plex a writable library is a worse idea than
one more VM.

## 2. The guest

`hosts/arr/default.nix`:

- `networking.hostName = "arr"`, domain `apps.rollenhagen.me` → `arr.apps.rollenhagen.me`;
- `eth0` `10.20.0.40/24`, gateway `10.20.0.1`;
- firewall: 22 only, from `guest.nix`. Container ports are docker's business;
- `fileSystems."/media"` = virtiofs `media`, `rw`, `nofail`, `x-systemd.automount`;
- `fileSystems."/srv/config"` = `/dev/disk/by-label/arr-config`, ext4, `noatime`;
- `virtualisation.oci-containers.backend = "docker"` and four containers;
- one oneshot creating the `arr` docker network, which the four container units are
  ordered `after` and `requires`.

`hosts/arr/domain.xml`: `<memoryBacking>` memfd/shared (mandatory for virtiofs),
`arr-os` on `vda`, `arr-config` on `vdb`, NIC on `br20` at `52:54:00:00:20:40`, and one
virtiofs device at `accessmode='passthrough'` over `/srv/ark/ephemeral/media`.

## 3. The containers, and why the paths are what they are

### 3.1 Path equality is the migration

\*arr stores *absolute* paths in its database, and transmission stores the per-torrent
download directory in its `.resume` files. The old containers saw these paths:

| In a container | Old compose mounted | This guest mounts |
|---|---|---|
| `/config` (sonarr) | `/ark/ephemeral/sonarr` | `/srv/config/sonarr` |
| `/config` (radarr) | `/ark/ephemeral/radarr` | `/srv/config/radarr` |
| `/config` (transmission) | `/ark/ephemeral/transmission` | `/srv/config/transmission` |
| `/app/config` (overseerr) | `/ark/ephemeral/overseerr` | `/srv/config/overseerr` |
| `/media` | `/ark/ephemeral/media` | `/media` |
| `/downloads` | `/ark/ephemeral/media/torrents` | `/media/torrents` |
| `/watch` | `…/media/torrents/watch` | `/media/torrents/watch` |

Every container-internal path is unchanged, so sonarr's root folder `/media/media/tv` and
transmission's `/downloads/...` still point at real files. Nothing in any database is
edited and no bind-mount shim is needed.

### 3.2 The `arr` network, for one reason

sonarr and radarr reach transmission at hostname **`transmission`** — docker DNS on the old
compose network, baked into their download-client settings. `virtualisation.oci-containers`
names each container after its attribute, so `transmission` still resolves, but only on a
user-defined network; the default bridge has no DNS. Hence `networks = [ "arr" ]` on all
four plus the `arr-network` oneshot that creates it before they start.

If a download client ever reports "unable to connect to transmission", this network is the
first thing to check: `docker network inspect arr` and `docker exec sonarr getent hosts transmission`.

### 3.3 What actually gets run

    docker run --name=sonarr --log-driver=journald \
      -e PGID=1000 -e PUID=1000 -p 8989:8989 \
      -v /srv/config/sonarr:/config -v /media:/media \
      --rm --network=arr --pull missing \
      lscr.io/linuxserver/sonarr:version-4.0.2.1183

`PUID`/`PGID` 1000 is `jim` on the guest, which is also what the old host used, so the
copied state keeps its owner. `--pull missing` means a pinned tag is only fetched once;
updating an image is a config edit and a rebuild, not a silent upstream change.

## 4. Bringing the existing data over (install day)

Nothing here has been run. Order matters.

1. **Confirm the old state is where you think it is.** On the old host (or wherever `ark`
   is mounted now):

       for d in transmission sonarr radarr overseerr; do du -sh /srv/ark/ephemeral/$d; done

   `homelab-old`'s compose files reference `/ark/ephemeral/…`; this repo's plex mounts
   `/srv/ark/ephemeral/media/media`, so the pool is at `/srv/ark` and the four directories
   are `/srv/ark/ephemeral/{transmission,sonarr,radarr,overseerr}`. If any is missing,
   stop — it changes §4.4.

2. **Stop the old stack.** A live SQLite database copied byte-for-byte opens cleanly and
   corrupts days later.

       cd /path/to/homelab-old && docker compose -f arr.yaml down

3. **Create and format the volumes** (on `hyper`):

       sudo zfs create -V 64G -s -o volblocksize=16K ark/vm/arr-os
       sudo zfs create -V 32G -s -o volblocksize=8K  ark/vm/arr-config
       sudo mkfs.ext4 -L arr-config /dev/zvol/ark/vm/arr-config

   The `-os` zvol stays unformatted; the image is written into it raw. Check `du -sh`
   against 32 GB in step 1 first — `zfs set volsize=64G` then an online `resize2fs` grows
   it later if needed.

4. **Copy the state into the volume:**

       sudo mkdir -p /mnt/arrconfig
       sudo mount /dev/zvol/ark/vm/arr-config /mnt/arrconfig
       for d in transmission sonarr radarr overseerr; do
         sudo rsync -aHAX --info=progress2 "/srv/ark/ephemeral/$d/" "/mnt/arrconfig/$d/"
         sudo chown -R 1000:1000 "/mnt/arrconfig/$d"
       done
       sudo umount /mnt/arrconfig

   Trailing slash on the source and the explicit destination directory: without both,
   rsync nests the tree one level deeper and the app starts with an empty config dir.

5. **Check transmission's download directory before first start.** It is in the copied
   `settings.json`:

       grep -o '"download-dir": *"[^"]*"' /mnt/arrconfig/transmission/settings.json

   It should be `/downloads` (or `/downloads/incomplete`). If the old host had it set to a
   host path such as `/ark/ephemeral/media/torrents`, the container will not find the
   files: change it to `/downloads/…` in that file while the volume is mounted, or set it
   in the UI afterwards, then let transmission recheck the torrents.

6. **Make the media tree writable by the guest.** `virtiofsd` runs as the unprivileged QEMU
   user on NixOS — `qemu-libvirtd:qemu-libvirtd` — and with an unprivileged daemon the
   guest's writes land on the host with *that* owner, not `1000`:

       sudo chgrp -R qemu-libvirtd /srv/ark/ephemeral/media
       sudo chmod -R g+rwX /srv/ark/ephemeral/media
       getent group qemu-libvirtd      # confirm the group exists before the chgrp

   This is the same user plex's read-only `virtiofsd` runs as, which is why files the arr
   containers create are immediately readable by plex. `jim` gets access through the group.
   It is metadata only, but it walks every inode — expect a pause on a large library.

7. **Build the image, write it, define, start:**

       nix build .#arr-image --out-link result-arr
       sudo qemu-img convert -O raw result-arr/*.qcow2 /dev/zvol/ark/vm/arr-os
       sudo systemctl restart libvirt-domains    # or nixos-rebuild switch on hyper
       virsh start arr && virsh console arr      # login jim / changeme, then passwd

8. **Verify, in this order:** `hostname -f` → `arr.apps.rollenhagen.me`; `ip -br addr` →
   `10.20.0.40`; `systemctl status arr-network docker-sonarr docker-transmission`;
   `curl -sI localhost:8989`; `ls /media/media` (the virtiofs mount, and the file count
   should match the host); `docker exec transmission ls /downloads | head`. Then open
   `http://10.20.0.40:8989` — the library should already be there with its root folder
   intact, and a torrent should show as seeding after the recheck.

9. **Plex is unaffected.** It keeps its read-only mount; new downloads appear under
   `/media/media/…` the same way they did before.

## 5. Router and DNS (on the UDM Pro)

- local DNS: `arr.apps.rollenhagen.me` → `10.20.0.40` (local resolver only; there is no
  reason to publish another internal address).
- forward **51413 tcp+udp** to `10.20.0.40` if you want inbound peers. Without it
  transmission still works, just with worse peer discovery.
- `10.10.10.10` (hyper) → TCP 22 on `10.20.0.40` for `scripts/deploy.sh arr`.
- if/when the proxy is added: `10.30.0.0/24` → `10.20.0.40` on the ports in use.

## 6. Not tested here

- the two zvols, the mkfs, the rsync, and the chown (need the real `ark`);
- `qemu-img convert` into `arr-os`, `virsh define`, first boot;
- **virtiofs with `accessmode='passthrough'` and writes** — plex has only ever mounted this
  export read-only. Writes arrive owned by `qemu-libvirtd` (§4.6); confirm with
  `touch /media/torrents/x` inside the guest and `ls -ln` on the host;
- whether the copied `settings.json`/databases were written by exactly these image tags.
  If sonarr or radarr complains that the database is from a newer version, the pin is wrong
  and the migration order in §1.3 has to be redone on the old host.

## 7. Deliberately not in this change

- reverse proxy hosts and SSO on `edge` (§1.2);
- a `scripts/create-arr-vm.sh` — `scripts/create-agent-vm.sh` exists because the agent VM
  was the first one; a second copy of the same script with a different zvol is duplication
  until there is a third;
- new \*arr versions, prowlarr/bazarr/lidarr, or anything else that is not in `arr.yaml`.
