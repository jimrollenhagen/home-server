# observability — ClickHouse + ClickStack (HyperDX) for the whole lab.
# VLAN 20 (apps), 10.20.0.50. Plan: PLAN-observability.md
#
# Layout:
#   /                        ext4 on ark/vm/observability-os (nix store, docker layers)
#   /srv/observability       ext4 on ark/vm/observability-data — survives a rebuild
#     clickhouse/            ClickHouse data (chown pinned below)
#     clickhouse-logs/       ClickHouse server logs
#     mongo/                 HyperDX users, dashboards, saved searches, alerts
{ config, lib, pkgs, net, ... }:
let
  obs = net.observability;

  # Uids the all-in-one image's processes actually run as. These are the Debian
  # image defaults (clickhouse 101, mongodb 999) and they are the one number in
  # this file worth measuring rather than trusting:
  #
  #   docker exec clickstack stat -c '%u:%g %n' /var/lib/clickhouse /data/db
  #
  # If the container starts and then dies with "Cannot create directory" or
  # mongo exits immediately, these two are why. Change them, rebuild.
  clickhouseUid = "101";
  clickhouseGid = "101";
  mongoUid = "999";
  mongoGid = "999";

  dataRoot = "/srv/observability";
in
{
  networking.hostName = "observability";
  networking.domain = obs.domain;   # observability.apps.rollenhagen.me

  networking.interfaces.eth0.ipv4.addresses = [
    { inherit (obs) address; prefixLength = obs.prefix; }
  ];
  networking.defaultGateway = "10.20.0.1";

  # ---------------------------------------------------------------------------
  # Storage
  # ---------------------------------------------------------------------------
  # A real block device, not virtiofs: ClickHouse writes and merges constantly
  # and SQLite-over-FUSE (HyperDX's Mongo) is worse. Formatted once on the host:
  #   mkfs.ext4 -L obs-data /dev/zvol/ark/vm/observability-data
  #
  # The LABEL is `obs-data`, not `observability-data`: ext4 labels are capped at
  # 16 bytes and mkfs silently truncates past that, so an 18-character label
  # produces a filesystem called `observability-da` and a mount that never
  # resolves. The zvol keeps the long name; only the label is short.
  #
  # noatime: ClickHouse re-reads its parts continuously and atime updates would
  # be pure write amplification on that volume.
  # Deliberately NOT `nofail`: if this volume is missing, ClickHouse would happily
  # write into the root filesystem behind the mount point and fill 32 GiB — so a
  # missing volume must stop the boot, loudly.
  #
  # `x-systemd.device-timeout` is the compromise: without it the default device
  # timeout is 90 s per boot attempt, which is what "A start job is running for
  # …observability-data" spends its time doing. 20 s gets you to the emergency
  # shell fast enough to be a diagnosis instead of a hang.
  fileSystems.${dataRoot} = {
    device = "/dev/disk/by-label/obs-data";
    fsType = "ext4";
    options = [ "noatime" "x-systemd.device-timeout=20s" ];
  };

  # ---------------------------------------------------------------------------
  # Network
  # ---------------------------------------------------------------------------
  # 22 comes from modules/guest.nix. Nothing here is reachable from the WAN; the
  # UDM rules in PLAN-observability.md §5.2 are what narrow it further.
  networking.firewall.allowedTCPPorts = [ 8080 4317 4318 ];

  # ---------------------------------------------------------------------------
  # ClickStack (ClickHouse + HyperDX + OTel collector + MongoDB, one image)
  # ---------------------------------------------------------------------------
  virtualisation.oci-containers = {
    backend = "docker";

    containers.clickstack = {
      # Pinned deliberately. ClickHouse schema migrations are forward-only, so a
      # bump is its own commit with a `zfs snapshot` of the data zvol first.
      image = "clickhouse/clickstack-all-in-one:2.49.0";

      # 8080 UI, 4317/4318 OTLP. 8123 (ClickHouse HTTP) is left unpublished on
      # purpose — `docker exec -it clickstack clickhouse-client` reaches the db.
      ports = [ "8080:8080" "4317:4317" "4318:4318" ];

      # Bind mounts, not named volumes, so a guest rebuild keeps history. Bind
      # mounts do NOT inherit ownership from the image — see the oneshot below.
      volumes = [
        "${dataRoot}/mongo:/data/db"
        "${dataRoot}/clickhouse:/var/lib/clickhouse"
        "${dataRoot}/clickhouse-logs:/var/log/clickhouse-server"
      ];

      environment = {
        # Without these two, logging in redirects the browser to localhost:8080:
        # HYPERDX_APP_URL defaults to `http://localhost` and FRONTEND_URL is
        # derived from it as HYPERDX_APP_URL:HYPERDX_APP_PORT, so the app has no
        # idea you opened it at 10.20.0.50. APP_URL is the origin WITHOUT the
        # port and without a trailing slash; FRONTEND_URL is the full public URL
        # and is what redirects and generated links use.
        #
        # When this moves behind Caddy on a name (§5.3 of the plan), both of
        # these become `https://observability.rollenhagen.me` — the hostname, not
        # the IP, and FRONTEND_URL without the :8080.
        HYPERDX_APP_URL = "http://${obs.address}";
        FRONTEND_URL = "http://${obs.address}:8080";

        # Sessions are signed with this. Without it the app generates a per-start
        # secret, so every container restart logs everyone out — which looks like
        # "my session keeps expiring" rather than a missing setting.
        EXPRESS_SESSION_SECRET = "263ad1c6949d3975681d9e0cedf6e1e18fdf5c5be76c6e99f197424123cf1098";
      };
    };
  };

  # ---------------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------------
  systemd.services =
    {
      # Creates the three directories with the ownership the container expects.
      # Needed because docker creates a missing bind-mount source as root:root,
      # and the images run as non-root uids — the failure is ClickHouse starting
      # and then dying on the first write, not a clean error.
      observability-data-perms = {
        description = "Ownership on the ClickStack data volume";
        wantedBy = [ "multi-user.target" ];
        unitConfig.RequiresMountsFor = [ dataRoot ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          install -d -o ${clickhouseUid} -g ${clickhouseGid} -m 0755 \
            ${dataRoot}/clickhouse ${dataRoot}/clickhouse-logs
          install -d -o ${mongoUid} -g ${mongoGid} -m 0755 ${dataRoot}/mongo
          # Only the top level of each tree; a recursive chown on every boot
          # would be slow and would fight what the containers write themselves.
          chown ${clickhouseUid}:${clickhouseGid} ${dataRoot}/clickhouse ${dataRoot}/clickhouse-logs
          chown ${mongoUid}:${mongoGid} ${dataRoot}/mongo
        '';
      };
    }
    // {
      "docker-clickstack" = {
        after = [ "observability-data-perms.service" ];
        requires = [ "observability-data-perms.service" ];
        # Without this the container can start before the data zvol is mounted
        # and ClickHouse writes into the 32 G root behind the mount point — you
        # find out when the root fills and the guest wedges.
        unitConfig.RequiresMountsFor = [ dataRoot ];
      };
    };
}
