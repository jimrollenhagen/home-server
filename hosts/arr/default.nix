# arr — the *arr stack, each service in its own docker container.
# VLAN 20 (apps), 10.20.0.40
#
# Paths are deliberately identical to the old compose stack, because the *arr
# apps store *absolute* paths in their SQLite databases and in transmission's
# resume files:
#
#   inside a container   old compose                       this guest
#   /config              /ark/ephemeral/<app>:/config      /srv/config/<app>:/config
#   /media               /ark/ephemeral/media:/media       /media:/media
#   /downloads           /ark/ephemeral/media/torrents     /media/torrents
#   /watch               .../media/torrents/watch          /media/torrents/watch
#
# So sonarr's root folder "/media/media/tv" and transmission's "/downloads/..."
# keep resolving with no database edit and no bind-mount shim.
{ config, lib, pkgs, net, ... }:
let
  # linuxserver.io images: the app process runs as the PUID/PGID given here,
  # which on this guest is `jim` — the same 1000:1000 the old host used, so the
  # files already under /srv/config keep their owner. (Only true once uids are
  # pinned — modules/guest.nix; before that, 1000 was `agent` on this guest.)
  puid = "1000";
  pgid = "1000";

  # Every container joins one user-defined bridge so they can reach each other
  # by name. sonarr/radarr's download-client settings point at `transmission`
  # (docker DNS), recorded when the old stack was configured — the container
  # name has to stay exactly that, or the download client fails to connect.
  network = "arr";
in
{
  networking.hostName = "arr";
  networking.domain = net.arr.domain;   # arr.apps.rollenhagen.me

  networking.interfaces.eth0.ipv4.addresses = [
    { inherit (net.arr) address; prefixLength = net.arr.prefix; }
  ];
  networking.defaultGateway = "10.20.0.1";

  # Nothing to open here: docker publishes each container's port itself, and
  # published ports bypass the NixOS firewall (it says so in the `ports`
  # option's own description). 22 comes from modules/guest.nix.

  # ---------------------------------------------------------------------------
  # Storage
  # ---------------------------------------------------------------------------

  # The library, read-write, exported from the host over virtiofs — the same
  # host directory plex mounts read-only, mounted here at the same /media path
  # sonarr/radarr saw on the old host.
  #
  # `automount` without an idle timeout: a dead virtiofsd must not block boot,
  # but the containers hold this mount open permanently, so an idle timeout
  # would only ever fail to unmount.
  fileSystems."/media" = {
    device = "media";
    fsType = "virtiofs";
    options = [ "rw" "nofail" "x-systemd.automount" ];
  };

  # Service state (sonarr/radarr/overseerr SQLite, transmission's settings.json,
  # resume files and torrent list) lives on a real block device, never on
  # virtiofs: SQLite over a FUSE/shared filesystem is how these libraries get
  # corrupted. Format it once on the host:
  #   mkfs.ext4 -L arr-config /dev/zvol/ark/vm/arr-config
  fileSystems."/srv/config" = {
    device = "/dev/disk/by-label/arr-config";
    fsType = "ext4";
    options = [ "noatime" ];
  };

  # ---------------------------------------------------------------------------
  # Containers
  # ---------------------------------------------------------------------------
  #
  # Every image is pinned to an explicit release tag, never :latest. A newer
  # *arr image migrates its SQLite schema forward with no way back, so the
  # migration and the version bump stay two separate steps: the guest came up
  # on the versions that wrote the data (PLAN-arr.md §1.3), and these are the
  # upstream stable releases as of 2026-12-21 (each tag's manifest `created`
  # matches its repo's `latest` — verified against ghcr.io / Docker Hub).
  # Bumping any of them again is one-way for the databases: snapshot the
  # arr-config zvol first, then deploy.
  #
  # Time zones are also left as they were: overseerr had TZ set, the other
  # three inherited UTC from the old host. Changing one shifts date-based
  # scheduled tasks; do it as its own change.
  virtualisation.oci-containers = {
    backend = "docker";

    containers = {
      transmission = {
        image = "lscr.io/linuxserver/transmission:4.1.5";
        environment = { PUID = puid; PGID = pgid; };
        networks = [ network ];
        volumes = [
          "/srv/config/transmission:/config"
          "/media/torrents:/downloads"
          "/media/torrents/watch:/watch"
        ];
        # 9091 is the web UI (sonarr/radarr reach it by container name, so this
        # is only for a browser); 51413 is the peer port, which needs the
        # router to forward it to 10.20.0.40.
        ports = [ "9091:9091" "51413:51413" "51413:51413/udp" ];
      };

      sonarr = {
        image = "lscr.io/linuxserver/sonarr:version-4.0.20.3014";
        environment = { PUID = puid; PGID = pgid; };
        networks = [ network ];
        volumes = [
          "/srv/config/sonarr:/config"
          "/media:/media"
        ];
        ports = [ "8989:8989" ];
      };

      radarr = {
        image = "lscr.io/linuxserver/radarr:version-7.0.3.10918";
        environment = { PUID = puid; PGID = pgid; };
        networks = [ network ];
        volumes = [
          "/srv/config/radarr:/config"
          "/media:/media"
        ];
        # The old compose file published radarr on 8989 as well — a typo, and
        # harmless there because it only used `expose`. Radarr listens on 7878.
        ports = [ "7878:7878" ];
      };

      overseerr = {
        image = "sctx/overseerr:1.35.0";
        environment = {
          LOG_LEVEL = "info";
          TZ = "America/Detroit";
          PORT = "5055";
        };
        networks = [ network ];
        volumes = [ "/srv/config/overseerr:/app/config" ];
        ports = [ "5055:5055" ];
      };
    };
  };

  # ---------------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------------
  systemd.services =
    {
      # `--network=arr` needs the network to exist first; docker only creates
      # the default bridge on its own.
      arr-network = {
        description = "create the docker network the arr containers share";
        wantedBy = [ "multi-user.target" ];
        after = [ "docker.service" "docker.socket" ];
        requires = [ "docker.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ${pkgs.docker}/bin/docker network inspect ${network} >/dev/null 2>&1 \
            || ${pkgs.docker}/bin/docker network create ${network}
        '';
      };
    }
    // lib.genAttrs
      [ "docker-transmission" "docker-sonarr" "docker-radarr" "docker-overseerr" ]
      (_: {
        after = [ "arr-network.service" ];
        requires = [ "arr-network.service" ];
        # A container started before /media or /srv/config is up would bind-mount
        # an empty directory from the root filesystem and then write into it —
        # media in the wrong place, silently. /media is an automount, so systemd
        # pulls in the automount unit rather than forcing the mount at boot.
        unitConfig.RequiresMountsFor = [ "/media" "/srv/config" ];
      });
}
