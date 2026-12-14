# MODULE — NixOS module; in a machine's module list, never read as data.
#
# `services.camera-feed`: `crates/camera-feed` on this box — Frigate detections in Slack's
# `#cameras`, with the whole chain (broker → subscription → Frigate → Slack) measured inside the
# process and reported on `/health`.
#
# ## Why this exists as its own service
#
# The feed was a Home Assistant automation (`Send Frigate Events to Doors Slack`, id
# `1698506846499`) that triggered on MQTT `frigate/events` and posted to `cameras` with a file URL
# from the Frigate *integration's* proxy view, `https://ha.int.leighhack.org/api/frigate/notifications/<id>/thumbnail.jpg`.
# On the 2026-12-12 14:11 restart that integration failed to load —
# `ModuleNotFoundError: No module named 'hass_web_proxy_lib'` — because HA's boot-time pip install
# could not reach PyPI or the wheels index (`Attempting install of hass-web-proxy-lib==0.0.8` /
# `Unable to install package … Failed to fetch: https://wheels.home-assistant.io/musllinux-index/…`,
# and `additional_ca` failed the same way on `aiofiles==24.1.0` in the same boot). Those views 404'd;
# Frigate's own `/api/events/<id>/thumbnail.jpg` answered 200 with 5904 bytes the whole time.
#
# So the picture was never a Frigate problem. It was a *dependency* problem in a component that had
# nothing to do with cameras, and nothing in the chain could say so: the broker was up, the
# subscription existed, the bot authenticated, and the channel went quiet. Home Assistant stays
# because it drives the Open/Close and printer automations; it is simply no longer in the path from
# a detection to a picture.
#
# ## Ordering, and why it is not `requires`
#
# The unit is `after` `podman-mqtt.service` and `podman-frigate.service` and `wants` both, not
# `requires`: `common/containers.nix` gives every container the never-give-up policy, so a broker
# that is momentarily down is retried by its own unit, and a hard dependency here would take
# camera-feed's restart policy out of its own hands. The process does not need the broker at the
# instant systemd starts it — rumqttc reconnects inside its own loop — but starting it before the
# broker exists produces a startup full of connection errors that look like the fault being fixed.
#
# ## The secret
#
# `slack_agent_env` is the existing sops secret (group `secrets`, `0440`), handed to the unit as an
# `EnvironmentFile`. systemd reads it as root, so the process has the token in its environment and
# never the path to it in `argv` (rule 13; the same shape as `machines/services1/services/slack-agent.nix`).
# No new key is added to `secrets/secrets.yaml`: every key there is decrypted by a `runCommand` over
# the whole file, so adding one dirties and restarts every unit that embeds one.
#
# ## Verification after a deploy
#
#   systemctl status camera-feed
#   curl -s http://127.0.0.1:8101/health            # 200 + the per-link verdict; 503 when broken
#   sudo podman exec mqtt mosquitto_sub -t 'camera-feed/heartbeat' -C 1
#   journalctl -u camera-feed --since "10 minutes ago"
#
# `docs/camera-slack-feed.md` owns the reasoning and the measurements; this file is the wiring.
{
  config,
  lib,
  CRANE,
  INFRA,
  ...
}: let
  cfg = config.services.camera-feed;

  HOSTS = import ../../../common/hosts.nix;
  ENV_FILE = "/run/secrets/slack_agent_env";

  cameraFeed = CRANE.crate {
    pname = "camera-feed";
    version = "0.1.0";
    member = "camera-feed";
    # Every path dependency `crates/camera-feed/Cargo.toml` names, transitive (`docs/building-rust-code.md`
    # owns the trap: crane stubs the `common-rs/` crates a member does not list here, so a missing one
    # is a build error, not a warning).
    sharedCrates = [
      "ctime"
      "http"
      "json"
      "service"
      "web"
    ];
  };

  flags =
    [
      "--broker"
      cfg.broker
      "--broker-port"
      (toString cfg.brokerPort)
      "--frigate"
      cfg.frigate
      "--channel"
      cfg.channel
      "--channel-id-file"
      cfg.stateFile
      "--full-frame"
      # `toString true` is "1" in Nix, which is not what a bool argument wants.
      (lib.boolToString cfg.fullFrame)
      "--cooldown"
      (toString cfg.cooldownS)
      "--canary-interval"
      (toString cfg.canaryS)
      "--reconcile"
      (toString cfg.reconcileS)
      "--grace"
      (toString cfg.graceS)
      "--bind"
      cfg.bind
      "--health-port"
      (toString cfg.port)
    ]
    # Only when the operator has declared one: the crate's own default is to ask Slack.
    ++ lib.optional (cfg.channelId != "") ("--channel-id " + cfg.channelId);
in {
  options.services.camera-feed = {
    enable =
      lib.mkEnableOption "camera-feed: Frigate detections in #cameras, with the chain self-checked"
      // {
        # Enabled by the import, like `./night-audit.nix`: this box runs Frigate, so importing the
        # module *is* the decision to run the feed (rule 22 — a module in the list with nothing setting
        # the flag is inert, not off).
        default = true;
      };

    broker = lib.mkOption {
      type = lib.types.str;
      default = HOSTS.services1;
      description = ''
        The broker's address. `common/hosts.nix`, not the `mqtt.int.leighhack.org` name: the name is
        what Frigate, HA and zigbee2mqtt dial (and `machines/services1/services/mqtt.nix` records what
        happened when that name stopped answering), but this unit runs on the same box as the broker,
        and an address from the table cannot be wrong in a way the flake cannot see.
      '';
    };

    brokerPort = lib.mkOption {
      type = lib.types.int;
      default = 1883;
      description = "1883. There is no 8883 listener on this broker (measured 2026-11-02), so TLS is not an option to configure here.";
    };

    frigate = lib.mkOption {
      type = lib.types.str;
      default = "http://${HOSTS.services1}:5000";
      description = "Frigate's API origin, the source of the thumbnail and of the reconciliation pass.";
    };

    channel = lib.mkOption {
      type = lib.types.str;
      default = "cameras";
      description = ''
        The Slack channel, by name. The id is resolved at start-up from `conversations.list` and is
        never written here — a hardcoded `C…` is a fact that rots the day somebody renames the
        channel (AGENTS.md rule 31).
      '';
    };

    channelId = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        An empty string means "ask Slack". Set it only if the bot's scopes do not include
        `channels:read`, in which case `conversations.list` cannot answer and the id has to be
        declared. `chat.postMessage` accepts a name, `files.completeUploadExternal` does not, so an
        unresolved channel costs the *picture*, not the alert: the feed falls back to a text post and
        `/health` says `channel … unresolved`.
      '';
    };

    fullFrame = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Attach the whole frame with Frigate's bounding box drawn on it, alongside the close-up crop.
        A detection is then one Slack message with two pictures. Set to `false` only if the channel
        should carry the crop alone; the "full frame" link on `/health` then reports `unknown`
        because the feed never asked.
      '';
    };

    stateFile = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/camera-feed/channel_id";
      description = ''
        Where the discovered Slack channel id is cached. The id is learned from the first post (the
        bot's scopes do not include `channels:read`, so `conversations.list` cannot see a private
        channel it is a member of), and without a cache every restart would make its first detection
        text-only. `StateDirectory` creates the directory for the DynamicUser.
      '';
    };

    cooldownS = lib.mkOption {
      type = lib.types.int;
      default = 120;
      description = ''
        Per camera+label, in seconds. Frigate publishes an event per tracked object; the same person
        at the rack generates several. The Home Assistant automation had `mode: single`, which
        suppressed overlaps by accident and logged "Already running" hundreds of times instead of
        deciding anything. This is a decision, and it is the reason the channel does not become a
        scroll.
      '';
    };

    canaryS = lib.mkOption {
      type = lib.types.int;
      default = 30;
      description = "Heartbeat publish interval on `camera-feed/heartbeat`, retained. See `crates/camera-feed/src/mqtt.rs`.";
    };

    reconcileS = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = "How often the reconciliation pass asks Frigate's HTTP API for the detections in the last window.";
    };

    graceS = lib.mkOption {
      type = lib.types.int;
      default = 300;
      description = "How long the subscription may be silent before `/health` calls it broken.";
    };

    bind = lib.mkOption {
      type = lib.types.str;
      default = "0.0.0.0";
      description = "The health page's bind. The page is the thing gatus and a human on the VLAN read; a `127.0.0.1` default would make the gatus row in `common/monitoring-endpoints.nix` unreachable from the box that runs the check.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8101;
      description = "The next free number in the band this network uses (8096-8099 are taken; 8100 is `llama-server` on aibox). Named in one place, read by the crate's default and the monitoring row.";
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = cameraFeed;
      description = "The `camera-feed` package (`CRANE.crate` over `crates/camera-feed`).";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [cfg.package];

    systemd.services.camera-feed = INFRA.mkNeverGiveUp {
      description = "camera-feed — Frigate detections to Slack, with the broker/subscription/Frigate/Slack chain self-checked";
      wantedBy = ["multi-user.target"];
      after = [
        "network-online.target"
        "podman-mqtt.service"
        "podman-frigate.service"
      ];
      wants = [
        "network-online.target"
        "podman-mqtt.service"
        "podman-frigate.service"
      ];
      serviceConfig = {
        ExecStart = "${cfg.package}/bin/camera-feed run " + lib.concatStringsSep " " flags;
        EnvironmentFile = ENV_FILE;
        DynamicUser = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        NoNewPrivileges = true;
        PrivateTmp = true;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
        # The token is in the environment; a crash must not leave it in a core file.
        LimitCORE = 0;
        StateDirectory = "camera-feed";
      };
    };
  };
}
