{
  config,
  pkgs,
  lib,
  ...
}:

# Alert rules for backup jobs and system health
{
  services.prometheus = {
    enable = true;
    port = 9090;

    rules = [
      (builtins.toJSON {
        groups = [
          {
            name = "backups";
            interval = "1m";
            rules = [
              {
                alert = "BackupJobFailed";
                expr = "node_systemd_unit_state{name=~\".*syncoid.*\\\\.service\", state=\"failed\"} == 1";
                for = "5m";
                labels.severity = "critical";
                annotations.summary = "Backup job failed on {{ $labels.instance }}";
                annotations.description = "Service {{ $labels.name }} is in failed state";
              }
            ];
          }
          {
            name = "zfs";
            interval = "1m";
            rules = [
              {
                alert = "ZFSPoolDegraded";
                expr = "zfs_pool_health > 0";
                for = "5m";
                labels.severity = "critical";
                annotations.summary = "ZFS pool {{ $labels.pool }} is degraded on {{ $labels.instance }}";
                annotations.description = "Health code {{ $value }} (0 ONLINE, 1 DEGRADED, 2 FAULTED); devices with a missing/invalid ZFS label count as UNAVAIL.";
              }
              {
                alert = "ZFSPoolLowSpace";
                expr = "(zfs_pool_free_bytes / zfs_pool_size_bytes) * 100 < 10";
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "ZFS pool {{ $labels.name }} low on space on {{ $labels.instance }}";
                annotations.description = "Only {{ $value | humanize }}% free space remaining";
              }
              {
                alert = "ZFSPoolCriticalSpace";
                expr = "(zfs_pool_free_bytes / zfs_pool_size_bytes) * 100 < 5";
                for = "5m";
                labels.severity = "critical";
                annotations.summary = "ZFS pool {{ $labels.name }} critically low on space on {{ $labels.instance }}";
                annotations.description = "Only {{ $value | humanize }}% free space remaining";
              }
              # NOTE: there is deliberately no scrub-error alert here. The
              # nixpkgs zfs exporter exposes no scrub metric (its pool metric
              # list ends at leaked/readonly), so a rule on
              # `zfs_pool_scrub_errors_total` can never fire — the GEN8-NAS
              # drive died for 4 weeks with a clean scrub, and the scrub line in
              # `zpool status` is the only place errors show up. Read it
              # directly: zpool status <pool>. See docs/gen8-drive.md.
            ];
          }
          {
            name = "smart";
            interval = "2m";
            rules = [
              # SMART is blind in two ways, and only one of them is visible in
              # Prometheus: a drive can be failing (SMARTHealth != OK) while the
              # scrape still works, and a scrape can return HTTP 200 with ZERO
              # series while `up` stays 1. smartctl_exporter 0.15.0 on SAS drives
              # does exactly the second thing (unregistered verify descriptors —
              # see docs/gen8-drive.md), so the absent() guards below are what
              # catches "no SMART data at all".
              {
                alert = "SMARTNoData";
                expr = "absent(smartctl_device_smart_status{instance=\"gen8-nas.grafton.lan\"})";
                for = "30m";
                labels.severity = "warning";
                annotations.summary = "gen8-nas smartctl exporter serves no SMART metrics";
                annotations.description = "Scrape is up but yields no smartctl_* series (exporter bug or all devices unreadable)";
              }
              {
                alert = "SMARTNoData";
                expr = "absent(smartctl_device_smart_status{instance=\"n40l-nas.grafton.lan\"})";
                for = "30m";
                labels.severity = "warning";
                annotations.summary = "n40l-nas smartctl exporter serves no SMART metrics";
                annotations.description = "Scrape is up but yields no smartctl_* series (exporter bug or all devices unreadable)";
              }
              {
                alert = "SMARTDeviceUnhealthy";
                expr = "smartctl_device_smart_status == 0";
                for = "5m";
                labels.severity = "critical";
                annotations.summary = "SMART reports {{ $labels.device }} unhealthy on {{ $labels.instance }}";
                annotations.description = "Drive {{ $labels.device }} failed its SMART health check";
              }
              # smartmontools exit-code bit 3 (8) = "SMART status check returned
              # DISK FAILING". SCSI/SAS drives report exit 4 routinely (the
              # ATA-oriented attribute query is unsupported), so >= 8 is the
              # signal, not > 0.
              {
                alert = "SMARTFailedExitStatus";
                expr = "smartctl_device_smartctl_exit_status >= 8";
                for = "15m";
                labels.severity = "warning";
                annotations.summary = "smartctl exit status {{ $value }} on {{ $labels.device }} ({{ $labels.instance }})";
                annotations.description = "smartmontools reports a SMART failure on {{ $labels.device }}";
              }
              {
                alert = "SMARTHighTemperature";
                expr = "smartctl_device_temperature{temperature_type=\"current\"} > 60";
                for = "15m";
                labels.severity = "warning";
                annotations.summary = "High temperature on {{ $labels.device }} on {{ $labels.instance }}";
                annotations.description = "Drive temperature is {{ $value }}°C";
              }
              # SCSI/SAS drives have no ATA attribute table: the counters live in
              # scsi_error_counter_log (read/write/verify) and the grown defect
              # list. These are the rules that actually fire on GEN8-NAS and
              # N40L-NAS.
              {
                alert = "SMARTSASUncorrectedReadErrors";
                expr = "smartctl_read_total_uncorrected_errors > 0";
                for = "10m";
                labels.severity = "critical";
                annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} has {{ $value }} uncorrected read errors";
                annotations.description = "SAS error counter log: uncorrected read errors. A healthy member of the same pool reports 0.";
              }
              {
                alert = "SMARTSASReadErrorsGrowing";
                expr = "increase(smartctl_read_total_uncorrected_errors[24h]) > 0";
                for = "10m";
                labels.severity = "critical";
                annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} is accruing uncorrected read errors ({{ $value }} in 24h)";
                annotations.description = "Media is actively failing, not just carrying historical errors.";
              }
              {
                alert = "SMARTSASGrownDefectList";
                expr = "smartctl_scsi_grown_defect_list > 0";
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} has {{ $value }} grown defect entries";
                annotations.description = "SCSI grown defect list is normally 0 on these HP MB8000JFECQ drives.";
              }
              {
                alert = "SMARTSASDefectsGrowing";
                expr = "increase(smartctl_scsi_grown_defect_list[24h]) > 0";
                for = "10m";
                labels.severity = "critical";
                annotations.summary = "{{ $labels.device }} on {{ $labels.instance }} gained {{ $value }} defect entries in 24h";
                annotations.description = "Servo/media degradation in progress — plan the replacement.";
              }
              # ATA/NVMe-only rules: harmless on the SAS hosts (the attributes
              # never exist there), useful on the ATA boxes.
              {
                alert = "SMARTReallocatedSectors";
                expr = "smartctl_device_attribute_value{attribute_name=\"Reallocated_Sector_Ct\"} > 0";
                for = "5m";
                labels.severity = "warning";
                annotations.summary = "Reallocated sectors detected on {{ $labels.device }} on {{ $labels.instance }}";
                annotations.description = "{{ $value }} reallocated sectors detected";
              }
              {
                alert = "SMARTPendingSectors";
                expr = "smartctl_device_attribute_value{attribute_name=\"Current_Pending_Sector\"} > 0";
                for = "5m";
                labels.severity = "warning";
                annotations.summary = "Pending sectors on {{ $labels.device }} on {{ $labels.instance }}";
                annotations.description = "{{ $value }} pending sectors detected";
              }
              {
                alert = "SMARTUncorrectableErrors";
                expr = "smartctl_device_attribute_value{attribute_name=\"Offline_Uncorrectable\"} > 0";
                for = "5m";
                labels.severity = "critical";
                annotations.summary = "Uncorrectable errors on {{ $labels.device }} on {{ $labels.instance }}";
                annotations.description = "{{ $value }} uncorrectable errors detected";
              }
              {
                alert = "SMARTHighErrorRate";
                expr = "rate(smartctl_device_attribute_value{attribute_name=~\".*Error.*\"}[1h]) > 0";
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "Increasing error rate on {{ $labels.device }} on {{ $labels.instance }}";
              }
            ];
          }
          {
            name = "network";
            interval = "30s";
            rules = [
              {
                # Physical NICs negotiate 1 Gb/s = 1.25e+08 bytes/s on this
                # fleet; a cable/switch glitch can drop the link to 100M
                # (1.25e+07) and stay there silently. Only fire while the
                # interface is up — a fully downed port is a different failure
                # (and normal for unused ports). Bridges/veths/tailscale are
                # excluded: br0 mirrors its slaves, the rest are virtual.
                alert = "EthernetLinkDegraded";
                expr = "node_network_speed_bytes{device=~\"(en|eth).*\"} < 1.25e+08 and node_network_up == 1";
                for = "2m";
                labels.severity = "warning";
                annotations.summary = "Ethernet link degraded on {{ $labels.instance }} ({{ $labels.device }})";
                annotations.description = "{{ $labels.instance }} {{ $labels.device }} negotiated {{ $value }} bytes/s instead of 1.25e+08 (1 Gb/s) — check cable/switch port";
              }
            ];
          }
          {
            name = "system_health";
            interval = "30s";
            rules = [
              {
                alert = "HighCPU";
                expr = "100 - (avg by (instance) (irate(node_cpu_seconds_total{mode=\"idle\"}[5m])) * 100) > 80";
                for = "10m";
                labels.severity = "warning";
                annotations.summary = "High CPU usage on {{ $labels.instance }}";
              }
              {
                alert = "HighMemory";
                expr = "(node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100 < 10";
                for = "5m";
                labels.severity = "warning";
                annotations.summary = "Low memory on {{ $labels.instance }}";
              }
              {
                alert = "DiskSpaceLow";
                expr = "(node_filesystem_avail_bytes{fstype!~\"tmpfs|fuse.*\"} / node_filesystem_size_bytes) * 100 < 10";
                for = "5m";
                labels.severity = "critical";
                annotations.summary = "Disk space low on {{ $labels.instance }}";
              }
              {
                alert = "ServiceDown";
                expr = "up{job=\"node\"} == 0";
                for = "2m";
                labels.severity = "critical";
                annotations.summary = "{{ $labels.instance }} is down";
              }
              {
                # Auxiliary exporters (smartctl/zfs/systemd) can be slow or
                # briefly unreachable without the host itself being down.
                alert = "ExporterDown";
                expr = "up{job!=\"node\"} == 0";
                for = "5m";
                labels.severity = "warning";
                annotations.summary = "{{ $labels.job }} exporter on {{ $labels.instance }} is unreachable";
              }
            ];
          }
        ];
      })
    ];

    # Scrape configs - tell Prometheus where to collect metrics
    scrapeConfigs = [
      {
        job_name = "node";
        static_configs = [
          {
            targets = [
              "n100-nas.grafton.lan:9100" # monitoring server itself
              "gen8-nas.grafton.lan:9100"
              "n40l-nas.grafton.lan:9100"
            ];
          }
        ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            regex = "([^:]+):.*";
            target_label = "instance";
            replacement = "$1";
          }
        ];
      }
      {
        job_name = "systemd";
        static_configs = [
          {
            targets = [
              "n100-nas.grafton.lan:9558"
              "gen8-nas.grafton.lan:9558"
              "n40l-nas.grafton.lan:9558"
            ];
          }
        ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            regex = "([^:]+):.*";
            target_label = "instance";
            replacement = "$1";
          }
        ];
      }
      {
        job_name = "zfs";
        static_configs = [
          {
            targets = [
              "n100-nas.grafton.lan:9134"
              "gen8-nas.grafton.lan:9134"
              "n40l-nas.grafton.lan:9134"
            ];
          }
        ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            regex = "([^:]+):.*";
            target_label = "instance";
            replacement = "$1";
          }
        ];
      }
      # New SMART scrape config
      {
        job_name = "smartctl";
        static_configs = [
          {
            targets = [
              "n100-nas.grafton.lan:9633"
              "gen8-nas.grafton.lan:9633"
              "n40l-nas.grafton.lan:9633"
            ];
          }
        ];
        # SMART checks are slow, scrape less frequently
        scrape_interval = "120s";
        # smartctl queries can exceed the 10s default on slow/degraded disks
        scrape_timeout = "30s";
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            regex = "([^:]+):.*";
            target_label = "instance";
            replacement = "$1";
          }
        ];
      }
      # zen3-nixos' model shim (hosts/zen3-nixos/ai/strata-swap.py): per-lane
      # requests/errors, wall seconds, tokens in/out, first-token latency,
      # DFlash2 draft attempts/acceptance, inflight, swap count + last swap
      # duration, and free VRAM on the R9700. Nothing else on the fleet reports
      # LLM telemetry, so this is the whole job.
      {
        job_name = "zen3-llm";
        metrics_path = "/swap/metrics/prometheus";
        scrape_interval = "15s";
        static_configs = [
          {
            targets = [ "192.168.49.50:80" ];
          }
        ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            regex = "([^:]+):.*";
            target_label = "instance";
            replacement = "zen3-nixos";
          }
        ];
      }
    ];

    alertmanagers = [
      {
        static_configs = [
          {
            targets = [ "localhost:9093" ];
          }
        ];
      }
    ];
  };

  # Alertmanager sends notifications
  services.prometheus.alertmanager = {
    enable = true;
    port = 9093;
    configuration = {
      global = {
        resolve_timeout = "5m";
      };
      route = {
        group_by = [
          "alertname"
          "instance"
        ];
        group_wait = "30s";
        group_interval = "5m";
        repeat_interval = "12h";
        receiver = "webhook";
      };
      receivers = [
        {
          name = "webhook";
          webhook_configs = [
            {
              url = "http://localhost:9095/alert"; # Your webhook receiver
              send_resolved = true;
            }
          ];
        }
      ];
    };
  };

  # Grafana for visualization
  services.grafana = {
    enable = true;
    settings = {
      security.secret_key = "SW2YcwTIb9zpOOhoPsMm"; # Not that secret...
      server = {
        http_addr = "0.0.0.0";
        http_port = 3000;
        root_url = "https://grafana.home.chrisdell.info";
      };
      # security = {
      #   admin_user = "admin";
      #   admin_password = "????";
      # };
      "auth.generic_oauth" = {
        enabled = "true";
        name = "Kanidm";
        client_id = "grafana";
        client_secret = "$__file{${config.sops.secrets.grafana_oidc_client_secret.path}}";
        scopes = "openid,profile,email,groups";
        auth_url = "https://kanidm.home.chrisdell.info/ui/oauth2";
        token_url = "https://kanidm.home.chrisdell.info/oauth2/token";
        api_url = "https://kanidm.home.chrisdell.info/oauth2/openid/grafana/userinfo";
        use_pkce = "true";
        use_refresh_token = "true";
        allow_sign_up = "true";
        login_attribute_path = "preferred_username";
        groups_attribute_path = "groups";
        role_attribute_path = "contains(grafana_role[*], 'GrafanaAdmin') && 'GrafanaAdmin' || contains(grafana_role[*], 'Admin') && 'Admin' || contains(grafana_role[*], 'Editor') && 'Editor' || 'Viewer'";
        allow_assign_grafana_admin = "true";
      };
    };
    provision = {
      enable = true;
      datasources.settings.datasources = [
        {
          name = "Prometheus";
          type = "prometheus";
          url = "http://localhost:9090";
          isDefault = true;
        }
      ];
    };
  };

  # Exporters on the monitoring server itself
  services.prometheus.exporters = {
    node = {
      enable = true;
      port = 9100;
      enabledCollectors = [ "systemd" ];
    };

    systemd = {
      enable = true;
      port = 9558;
    };

    # ZFS exporter
    zfs = {
      enable = true;
      port = 9134;
    };

    # SMART exporter
    smartctl = {
      enable = true;
      port = 9633;
      # Specify which devices to monitor (optional, auto-detects if not set)
      # devices = [ "/dev/sda" "/dev/sdb" "/dev/nvme0n1" ];
    };
  };

  # Add to monitoring server config
  # journalctl -u alert-webhook -f
  systemd.services.alert-webhook = {
    description = "Alert Webhook to Curl";
    wantedBy = [ "multi-user.target" ];
    script = ''
      ${pkgs.python3}/bin/python3 ${pkgs.writeText "webhook.py" ''
        from http.server import HTTPServer, BaseHTTPRequestHandler
        import json
        import subprocess

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers['Content-Length'])
                data = json.loads(self.rfile.read(length))

                for alert in data.get('alerts', []):
                    status = alert.get('status')
                    labels = alert.get('labels', {})
                    annotations = alert.get('annotations', {})

                    message = f"{status.upper()}: {annotations.get('summary', 'Alert')}"

                    # Your curl command here - customize as needed
                    subprocess.run([
                        '${lib.getExe pkgs.curl}', '-X', 'POST',
                        'https://notify.home.chrisdell.info',
                        '-H', 'Content-Type: application/json',
                        '-d', json.dumps({'title':'Prometheus','message':message})
                    ])

                self.send_response(200)
                self.end_headers()

            def log_message(self, format, *args):
                pass

        HTTPServer(('0.0.0.0', 9095), Handler).serve_forever()
      ''}
    '';
  };
}
