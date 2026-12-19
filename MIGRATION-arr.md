# MIGRATION — turning the `arr` VM on

The executable order for `PLAN-arr.md`. Every step has a check; if a check fails, stop there
rather than continuing, because the next step assumes it.

Read `PLAN-arr.md` §4.0 first: the library is hardlinked into the torrents (2,665 files),
so it is exported in place and **never copied** — no step below touches `media/media` or
`media/torrents` except a `chmod` on group ownership.

State of the lab when this was written (checked as `agent@hyper`, 2026-12-15): `hyper` has
been up 49 days, `plex`/`edge`/`agent` are all running, `ark` is ONLINE with 15.4 T free,
`/` has 205 G free, and there is no docker on `hyper` — the old stack is not running here.
`ark/vm/{arr-os,arr-config}` do not exist yet.

## 0. Preconditions

- [ ] **The pool's error flag is cleared.** `zpool status -x` currently reports "One or more
      devices has experienced an unrecoverable error" — 6 write-checkum errors spread over
      three of the four raidz2 disks (2/1/3), last scrub Dec 1 repaired 192K with 0 errors
      and `errors: No known data errors`. That reads like a past power/cable event, not a
      dying disk, but you are about to read the whole tree and write several GB:

          sudo zpool status -v ark        # look at READ/WRITE/CKSUM per disk
          sudo zpool clear ark            # only after the above looks like history
          sudo zpool status -x            # want: "all pools are healthy"

      If `zpool clear` is followed by new errors, stop and deal with the disk first.
- [ ] **Free space.** `zfs list ark` shows ~15 T available; the zvols take 80 G of that and
      the copy takes 390 MB.
- [ ] **The old stack is stopped, everywhere.** `hyper` has no docker, so if the old host is
      retired this is already true. If it is still bootable, stop the four containers there
      and leave them stopped — two sonarrs sharing one copied database fight over it.
- [ ] **The checkout on `hyper` is at the commit with `hosts/arr/`:**

          cd ~/home-server && git log -1 --oneline      # want 389e24d or later

## 1. Update the checkout

On `hyper`, as `jim`:

    cd ~/home-server
    git pull --ff-only
    git log -1 --oneline
    ls hosts/arr            # default.nix  domain.xml

Check: `nix flake show 2>/dev/null | grep arr` lists `arr-image`.

## 2. Create the two zvols

    sudo zfs create -V 64G -s -o volblocksize=16K ark/vm/arr-os
    sudo zfs create -V 16G -s -o volblocksize=8K  ark/vm/arr-config
    sudo mkfs.ext4 -L arr-config /dev/zvol/ark/vm/arr-config

Do **not** `mkfs` `arr-os` — the guest image is written into it raw.

Check: `blkid /dev/zvol/ark/vm/arr-config` → `LABEL="arr-config" … TYPE="ext4"`, and
`zfs list -o name,used,refer,volsize ark/vm` shows both.

## 3. Make the media tree writable by the virtiofs daemon

`virtiofsd` runs as `qemu-libvirtd` (uid/gid **301**) and performs the guest's syscalls as
itself, so uid 301's write access — not the guest's idea of ownership — is what has to be
true. The tree is already group-owned correctly and 12,347 of 12,453 files are already 664;
106 files and 192 directories are not:

    getent passwd qemu-libvirtd                        # expect 301:301
    sudo chgrp -R qemu-libvirtd /srv/ark/ephemeral/media
    sudo chmod -R g+rwX /srv/ark/ephemeral/media

Check: `find /srv/ark/ephemeral/media ! -perm -g+w | wc -l` → `0`.

## 4. Copy the four config directories into the zvol

    sudo mkdir -p /mnt/arrconfig
    sudo mount /dev/zvol/ark/vm/arr-config /mnt/arrconfig
    for d in transmission sonarr radarr overseerr; do
      sudo rsync -aHAX --info=progress2 "/srv/ark/ephemeral/$d/" "/mnt/arrconfig/$d/"
      sudo chown -R 1000:1000 "/mnt/arrconfig/$d"
    done

    # before unmounting, check what transmission will think its download dir is
    sudo grep -o '"download-dir": *"[^"]*"' /mnt/arrconfig/transmission/settings.json
    sudo grep -o '"incomplete-dir": *"[^"]*"' /mnt/arrconfig/transmission/settings.json

Then:

    sudo umount /mnt/arrconfig

Checks:

- `sudo du -sh /mnt/arrconfig/*` → ~56 M, 201 M, 132 M, 1.4 M (mount it again to look, or
  compare counts instead).
- `sudo find /mnt/arrconfig -type f | wc -l` → **2716** (1613 + 601 + 464 + 38). A number
  close to double that means rsync nested a directory one level too deep.
- **The download dir must be `/downloads` or a path *under* it.** In the container,
  `/downloads` is `/media/torrents`, which is where the existing 9,694 torrent files live.
  If `settings.json` says something like `/ark/ephemeral/media/torrents`, edit it to
  `/downloads` (or `/downloads/complete`) while the volume is mounted — otherwise
  transmission starts with every torrent showing "missing files" and does not seed.
- `sonarr.db-wal` / `sonarr.db-shm` are present from an unclean shutdown. Copying db + wal
  together is fine — SQLite replays it on open — as long as nothing is writing. Deleting the
  stale `-shm` is optional; it is a rebuildable index.

## 5. Build the image and write it into `arr-os`

    nix build .#arr-image --out-link result-arr
    ls result-arr/*.qcow2                     # nixos-image-qcow2-<rev>-x86_64-linux.qcow2
    sudo qemu-img convert -O raw result-arr/*.qcow2 /dev/zvol/ark/vm/arr-os

Check: `sudo fdisk -l /dev/zvol/ark/vm/arr-os` shows a partition table with a Linux
partition; `sudo blkid /dev/zvol/ark/vm/arr-os` shows an ext4 **partition** (probably
labelled `nixos`).

## 6. Define the domain

    scripts/deploy.sh hyper            # plain local switch; the oneshot redefines domains

That runs `libvirt-domains`, which now defines `arr` as well (the XML is in the store, pinned
by the flake).

Check: `virsh list --all` shows `arr` **shut off** next to plex/edge/agent, and
`virsh dumpxml arr | grep -c "<filesystem"` → `1`.

If the switch did not run the oneshot:

    sudo systemctl restart libvirt-domains && journalctl -u libvirt-domains -n 20

## 7. First boot

    virsh start arr
    virsh console arr          # login jim / changeme, then `passwd`; ^] to leave the console

In the guest:

    hostname -f                # arr.apps.rollenhagen.me
    ip -br addr                # eth0 10.20.0.40/24
    findmnt -no FSTYPE,SOURCE,TARGET /media /srv/config
    ls /media/media /media/torrents
    systemctl status arr-network docker-sonarr docker-radarr docker-transmission docker-overseerr --no-pager

`/media` should be `virtiofs media`, `/srv/config` an `ext4` on `/dev/vdb`. If `/media` is
empty and `findmnt` shows nothing, the automount failed — `systemctl status media.mount` and
`journalctl -u virtiofsd` on **hyper** say why (almost always the uid-301 permissions in
step 3).

## 8. Prove hardlinks and ownership still work

The one thing that would silently cost you terabytes. Inside the guest, pick a library file
that is already hardlinked (link count 2) and link it again:

    cd /media
    f=$(find media/tv -type f -links 2 -print -quit); echo "$f"
    docker exec sonarr stat -c '%h %i %n' "/media/$f"      # 2  <inode>
    docker exec sonarr ln "/media/$f" /media/torrents/hltest
    docker exec sonarr stat -c '%h %i %n' "/media/$f"      # 3  same inode
    docker exec sonarr rm /media/torrents/hltest
    docker exec sonarr stat -c '%h %i %n' "/media/$f"      # back to 2

If `ln` fails with `Invalid cross-device link`, `/media` and `/downloads` are not the same
mount and the whole path layout is wrong — stop and re-read `PLAN-arr.md` §3.1.

Then on **hyper**: `ls -ln /media...` isn't available — use the host path:

    sudo ls -ln /srv/ark/ephemeral/media/torrents | head

New files created from the guest are owned by **301** (`qemu-libvirtd`), not 1000. That is
expected, and it is why plex can read what arr writes.

## 9. Point the network at it

On the UDM Pro:

- [ ] local DNS: `arr.apps.rollenhagen.me` → `10.20.0.40` (local resolver only).
- [ ] `10.10.10.10` (hyper) → `10.20.0.40` TCP 22, so `scripts/deploy.sh arr` works.
- [ ] optional: forward WAN TCP+UDP **51413** → `10.20.0.40` for inbound peers.

Checks: `ping arr.apps.rollenhagen.me` from the laptop; `nc -vz 10.20.0.40 8989`.

The four UIs are plain ports on VLAN 20 — `http://10.20.0.40:8989` (sonarr), `:7878`
(radarr), `:5055` (overseerr), `:9091` (transmission). Docker publishes them, which bypasses
the guest firewall, so nothing else needs opening. There is no proxy and no SSO; see
`PLAN-arr.md` §1.2.

## 10. Confirm the stack actually works, then retire the old directories

In the UI, in this order:

1. **transmission** (`:9091`) — torrents are listed; force a re-verify on one and confirm it
   goes to "Seeding" rather than "Missing files". This is the `download-dir` check from
   step 4, end to end.
2. **sonarr** (`:8989`) → Settings → Download Clients → Test on "Transmission". Fails only
   if the `arr` docker network or the container name is wrong; `docker exec sonarr getent
   hosts transmission` narrows it.
3. Add or grab a *small* release and let it import. Then check the link count as in step 8
   on the new file — it should be 2, meaning it hardlinked instead of copying.
4. **radarr** (`:7878`) → same download-client test.
5. **overseerr** (`:5055`) — loads, and its requests can still see both \*arr instances.
6. **plex** — play something that was just imported. It is a separate VM with a read-only
   mount of the same tree; if a new file does not show, Plex needs a library scan, not a fix.

Only after all six: keep `/srv/ark/ephemeral/{transmission,sonarr,radarr,overseerr}` for a
week untouched (they are the rollback — the schema migration is one-way), then delete them.
**Do not run the old and new instances at the same time.**

## 11. Day-2

    scripts/deploy.sh arr          # after any change to hosts/arr/ or the pinned image tags

- Containers restart with the guest; `arr` is `virsh autostart`-enabled, so a host reboot
  brings the whole stack back.
- Changing a container is an edit to `hosts/arr/default.nix` + `deploy.sh arr`; a tag bump
  is the same edit, and should be done *after* step 10 has proved the data works on the
  pinned versions.
- Logs: `journalctl -u docker-sonarr` on the guest (the containers log to journald).
- Disk: `docker system df` in the guest; the root zvol is 64 G and the Nix store GC runs
  weekly.
