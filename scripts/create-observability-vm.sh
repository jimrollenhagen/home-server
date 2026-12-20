#!/usr/bin/env bash
# Create the observability VM's disks and start the domain. Run on hyper, from
# the flake checkout, as root:
#
#     sudo scripts/create-observability-vm.sh
#
# Two zvols: the OS (re-imaged from the flake) and the data volume that holds
# ClickHouse and HyperDX's Mongo. The data volume is what makes a rebuild cheap,
# so this script refuses to touch one that already has a filesystem — only
# FORCE=1 reimages the OS, and even then the data volume is left alone.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "run me with sudo (zfs, qemu-img and virsh all need root)" >&2
  exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")/.."

zvol=${ZVOL:-ark/vm/observability-os}
data=${DATA:-ark/vm/observability-data}
size=${SIZE:-32G}
datasize=${DATASIZE:-64G}
image=/tmp/observability-image

if ! zfs list "$zvol" >/dev/null 2>&1; then
  echo "creating $zvol ($size)"
  zfs create -V "$size" -s -o volblocksize=16K "$zvol"
fi

if ! zfs list "$data" >/dev/null 2>&1; then
  echo "creating $data ($datasize)"
  zfs create -V "$datasize" -s -o volblocksize=16K "$data"
fi

# The label is 8 characters on purpose: ext4 caps labels at 16 bytes and mkfs
# truncates silently beyond that, so `observability-data` comes out as
# `observability-da` and the guest's by-label mount never resolves.
label=obs-data

if ! blkid "/dev/zvol/$data" >/dev/null 2>&1; then
  echo "formatting $data (ext4, label $label)"
  mkfs.ext4 -L "$label" "/dev/zvol/$data"
else
  echo "$data already holds a filesystem; leaving it alone"
  current=$(blkid -s LABEL -o value "/dev/zvol/$data" || true)
  if [ "$current" != "$label" ]; then
    echo "  ...but its label is '$current', not '$label' — the guest will not find it." >&2
    echo "  fix it with: e2label /dev/zvol/$data $label" >&2
  fi
fi

if [ "${FORCE:-0}" != 1 ] && blkid "/dev/zvol/$zvol" >/dev/null 2>&1; then
  echo "$zvol already holds a filesystem; not overwriting (FORCE=1 to reimage)" >&2
  exit 1
fi

echo "building the image"
nix build .#observability-image --out-link "$image"

echo "writing it to /dev/zvol/$zvol"
# The file name carries the nixpkgs revision
# (nixos-image-qcow2-<version>-<system>.qcow2), so find it rather than pin it.
qcow2=$(find "$image" -maxdepth 1 -name '*.qcow2' -print -quit)
if [ -z "$qcow2" ]; then
  echo "no .qcow2 under $image" >&2
  exit 1
fi
qemu-img convert -O raw "$qcow2" "/dev/zvol/$zvol"

systemctl restart libvirt-domains
virsh start observability || true

cat <<'EOF'

observability is defined. First boot:

    virsh console observability      # login jim / changeme, then `passwd`

then check `hostname -f` (observability.apps.rollenhagen.me), `ip -br addr`
(10.20.0.50), and `df -h /srv/observability` (64 G).

The container's uid is the one thing in hosts/observability/default.nix worth
verifying rather than trusting — if ClickHouse dies on "Cannot create
directory" or mongo exits immediately:

    docker exec clickstack stat -c '%u:%g %n' /var/lib/clickhouse /data/db

and correct clickhouseUid/mongoUid to match.

PLAN-observability.md §3.4 continues from there (account, ingestion key, agents).
EOF
