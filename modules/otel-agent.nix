# Host telemetry agent: one OpenTelemetry collector on every machine.
#
# Imported by modules/guest.nix (plex, edge, agent, arr, observability) and by
# hosts/hyper, so there is no per-host agent list to keep in sync. Identity comes
# from the machine's own networking config: add a guest and it starts reporting.
#
# Two signals, one destination — the ClickStack collector on the observability VM:
#   host_metrics  cpu, memory, disk, filesystem, network, load, paging, processes
#   journald     unit logs, plus (on arr) docker container logs, because the arr
#                containers run the journald log driver: CONTAINER_NAME and
#                IMAGE_NAME arrive as journal fields and are mapped to attributes
#
# The scrape/export interval and the exclusions below are the parts that matter:
# zram, loop devices, veth pairs, the nix store bind-mount and docker's overlay
# mounts each add series nobody will ever chart.
{ config, lib, pkgs, net, ... }:
let
  endpoint = "http://${net.observability.address}:4318";

  configFile = pkgs.writeText "otel-agent.yaml" ''
    receivers:
      host_metrics:
        collection_interval: 60s
        root_path: /
        scrapers:
          # The `*.utilization` metrics are DISABLED by default in the
          # hostmetrics scrapers — `system.cpu.time` and `system.memory.usage`
          # ship, `system.cpu.utilization` does not, so a chart of it looks
          # empty while the pipeline is working perfectly. Verified by running
          # the collector and diffing the exported metric names. Enabling a
          # metric here adds it; it does not disable the scraper's defaults.
          cpu:
            metrics:
              system.cpu.utilization:
                enabled: true
          load: {}
          memory:
            metrics:
              system.memory.utilization:
                enabled: true
          paging:
            metrics:
              system.paging.utilization:
                enabled: true
          disk:
            # match_type is not optional: leave it out and the scraper fails to
            # build on an empty match type, and the collector refuses to start —
            # the whole agent, not just this scraper.
            exclude:
              match_type: regexp
              devices: ["^loop[0-9]+$", "^zram[0-9]+$", "^dm-[0-9]+$"]
          filesystem:
            metrics:
              system.filesystem.utilization:
                enabled: true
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
              match_type: regexp
              interfaces: ["^lo$", "^veth.*", "^br-[0-9a-f]+$", "^docker0$"]
          processes: {}
      journald:
        directory: /var/log/journal
        priority: info
        # Offset checkpoints live in file_storage/checkpoints, so a restart
        # resumes instead of re-reading or skipping.
        start_at: end
        storage: file_storage/checkpoints
        # Without this the docker fields (CONTAINER_NAME, IMAGE_NAME) are not
        # exported at all and every container log arrives unattributed.
        all: true

    extensions:
      file_storage/checkpoints:
        directory: /var/lib/otel-agent/storage
        create_directory: true

    processors:
      memory_limiter:
        check_interval: 1s
        limit_mib: 96
      resource:
        attributes:
          - key: host.name
            value: ${config.networking.fqdn}
            action: upsert
          - key: service.namespace
            value: homelab
            action: upsert
          - key: deployment.environment
            value: prod
            action: upsert
      attributes/containers:
        actions:
          - key: container.name
            from_attribute: CONTAINER_NAME
            action: upsert
          - key: container.image
            from_attribute: IMAGE_NAME
            action: upsert
      batch:
        timeout: 10s
        send_batch_size: 2048

    exporters:
      otlp_http/clickstack:
        endpoint: ${endpoint}
        compression: gzip
        headers:
          authorization: "${net.otelIngestKey}"
        timeout: 10s
        retry_on_failure:
          enabled: true
          initial_interval: 5s
          max_elapsed_time: 300s
        sending_queue:
          enabled: true
          num_consumers: 4
          queue_size: 5000

    service:
      extensions: [file_storage/checkpoints]
      telemetry:
        logs:
          level: info
        # No `metrics:` block: the collector's own telemetry moved off
        # `metrics.address` and the old key is now a hard config error in 0.155
        # ("MetricsConfigV030 has invalid keys: address"). Self-telemetry is not
        # needed here — the machine's own hostmetrics already cover the agent.
      pipelines:
        metrics:
          receivers: [host_metrics]
          processors: [memory_limiter, resource, batch]
          exporters: [otlp_http/clickstack]
        logs:
          receivers: [journald]
          processors: [memory_limiter, resource, attributes/containers, batch]
          exporters: [otlp_http/clickstack]
  '';
in
{
  # The journald receiver reads /var/log/journal. NixOS defaults to
  # `storage = "auto"`, which falls back to a volatile journal in /run when
  # /var/log/journal has never been created — and then the receiver silently
  # finds nothing. Forcing persistent storage makes the directory exist on every
  # machine and keeps a boot's logs across a reboot, which is the whole point of
  # collecting them.
  # (`services.journald.storage` is the old name — renamed to this in 26.11, and
  # setting the old one still works but warns.)
  services.journald.settings.Journal.Storage = lib.mkDefault "persistent";

  systemd.services.otel-agent = {
    description = "OpenTelemetry collector: host metrics + journald, to ClickStack";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    # The journald receiver shells out to journalctl, which is not in the unit's
    # PATH by default; without pkgs.systemd the logs pipeline fails per-scrape
    # while the metrics pipeline keeps working — a half-alive collector.
    path = [ pkgs.systemd pkgs.coreutils ];

    serviceConfig = {
      ExecStart = "${pkgs.opentelemetry-collector-contrib}/bin/otelcol-contrib --config=${configFile}";

      DynamicUser = true;
      # Its only privileged-looking need: read /var/log/journal. Without this
      # group the service starts, logs nothing, and the logs pipeline is empty.
      SupplementaryGroups = [ "systemd-journal" ];
      StateDirectory = "otel-agent";

      Restart = "always";
      RestartSec = 10;

      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = true;
      ReadWritePaths = [ "/var/lib/otel-agent" ];
    };
  };
}
