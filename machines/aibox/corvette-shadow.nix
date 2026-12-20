# MODULE — NixOS module; in a machine's module list, never read as data.
# corvette-shadow: corvette-nvr on aibox recording the same cameras Frigate
# records on services1, so the two can be compared room by room, event by
# event. This is a comparison rig, not a replacement decision.
#
# The pin is upstream main `2eb5d10` (2026-12-20). Bump it when
# `cjdell/corvette-nvr` PR #180 (per-label object filters in config and the
# Frigate importer) lands upstream: until then the schema has no `objects` key
# and the live pipeline builds no tracker (`tracker: None` in
# `bins/corvette-nvr/src/analysis.rs`), so the filters we wrote are inert in
# the shadow. This rig measures ingest, motion, decode and recording only.
#
# Deliberately unset: `frigate_mqtt` compat publish. corvette's publish-only
# mode speaks the `frigate/events` topic; publishing it into `mqtt.int` would
# make corvette events indistinguishable from Frigate's for Home Assistant and
# for `crates/camera-feed` (`docs/camera-slack-feed.md`). The comparison needs
# two separate event streams, not one merged one.
#
# Cameras: the eight Frigate feeds that are on the air. The Hikvisions and the
# OpenIPC unit share the Basic-auth password that sops renders to
# `/run/secrets/CORVETTE_RTSP_PASSWORD`; the `${...}` placeholder below stays
# unexpanded in the file and corvette resolves it at startup (AGENTS.md rule
# 13). cam5 (`pi_room`) gates RTSP with thingino's qop-less Digest; native
# ingest against it was proven from this box on 2026-12-20, so it runs with the
# vendor default creds inline.
#
# Decode is VA-API on this box's Radeon 660M/680M iGPU. NixOS puts neither libva
# nor mesa's radeonsi VA-API driver on the system loader path, so the unit names
# them in `LD_LIBRARY_PATH`. Measured 2026-12-20: without that line corvette logs
# `hardware decode unavailable; falling back to software CPU decode codec=H264
# stage=Library` and the cameras cost 213 % of a core; with it it logs
# `opened VA-API H264 decoder on "/dev/dri/renderD128"` and the same set costs
# 116 %. Of that, ~320 ms per MobileNet inference run is the ceiling, not decode.
# The numbers, the segment volumes and the read-back commands are in
# `docs/corvette-shadow-2026-12-20.md`. Retention is 1 day: a shadow needs a
# rolling window, not an archive.
#
# How to compare the two systems after a run (read-only):
#   Frigate:  ssh services1 'sudo podman stats frigate' and the event-DB copy
#             recipe in docs/frigate-false-positives-2026-11-12.md §9.
#   corvette: there is no sqlite3 on this box; python3 has sqlite3 in its
#             standard library:
#               sudo python3 -c "import sqlite3; d=sqlite3.connect('/var/lib/corvette-shadow/recordings/index.sqlite'); print(d.execute('select camera_id,count(*),sum(segment_size_bytes) from recording_segments group by camera_id').fetchall())"
#   CPU/RAM:  systemd's cgroup is the honest number, because the process is
#             multithreaded: read usage_usec from
#             /sys/fs/cgroup/system.slice/corvette-shadow.service/cpu.stat twice
#             a minute apart and divide.
{
  config,
  lib,
  pkgs,
  CRANE,
  INFRA,
  ...
}: let
  cfg = config.services.corvette-shadow;

  # corvette-nvr is not a flake (no flake.nix in the repo), so it enters as a
  # pinned tree rather than a flake input. Crane's plain `buildPackage` builds it:
  # its own Cargo.lock, no workspace stubs, nothing shared with the fleet crates.
  # `buildRelease` is not an attribute of this crane pin — reading it is the eval
  # error the first deploy of this module hit — so the release build and the install
  # are stated here rather than assumed.
  corvetteSrc = pkgs.fetchFromGitHub {
    owner = "luizbon";
    repo = "corvette-nvr";
    rev = "2eb5d10886c524998b90baa65a57e5a645874010";
    sha256 = "10g1a60mpv2dxwgbhg7nyskm7i8nlxappkx2ccgrwl5y5kshwkgq";
  };

  corvette = CRANE.craneLib.buildPackage {
    src = corvetteSrc;
    cargoBuildCommand = "cargo build --release -p corvette-nvr";
    cargoExtraArgs = "--locked";
    doCheck = false;
    installPhaseCommand = ''
      mkdir -p $out/bin
      cp target/release/corvette-nvr $out/bin/corvette-nvr
    '';
  };

  # `''${...}` in an indented string emits a literal `${...}`: the placeholder
  # is for corvette's secret resolver, not for Nix.
  configFile = pkgs.writeText "corvette-shadow.yaml" ''
    # Rendered by machines/aibox/corvette-shadow.nix. Do not hand-edit.
    storage:
      # Relative to the config file, by the rule in the comment above.
      directory: recordings
    defaults:
      detect:
        fps: 5
      record:
        enabled: true
        continuous_days: 1
        motion_days: 1
      snapshots:
        enabled: true
    cameras:
      main_space:
        streams: [{url: "rtsp://admin:''${CORVETTE_RTSP_PASSWORD}@main_space.int.leighhack.org", roles: [record, detect]}]
        decode: true
        hwaccel: vaapi
        mobilenet: true
        motion: {contour_area: 20}
      social_space:
        streams: [{url: "rtsp://root:''${CORVETTE_RTSP_PASSWORD}@cam9.int.leighhack.org:554/stream=0", roles: [record, detect]}]
        decode: true
        hwaccel: vaapi
        mobilenet: true
        motion: {contour_area: 20}
      woodwork:
        streams: [{url: "rtsp://admin:''${CORVETTE_RTSP_PASSWORD}@woodwork.int.leighhack.org", roles: [record, detect]}]
        decode: true
        hwaccel: vaapi
        mobilenet: true
        motion: {contour_area: 20}
      workshop:
        streams: [{url: "rtsp://admin:''${CORVETTE_RTSP_PASSWORD}@workshop.int.leighhack.org", roles: [record, detect]}]
        decode: true
        hwaccel: vaapi
        mobilenet: true
        motion: {contour_area: 20}
      workshop_corridor:
        streams: [{url: "rtsp://admin:''${CORVETTE_RTSP_PASSWORD}@workshop-corridor.int.leighhack.org", roles: [record, detect]}]
        decode: true
        hwaccel: vaapi
        mobilenet: true
        motion: {contour_area: 20}
      pi_room:
        streams: [{url: "rtsp://thingino:thingino@cam5.int.leighhack.org:554/ch1", roles: [record, detect]}]
        decode: true
        hwaccel: vaapi
        mobilenet: true
        motion: {contour_area: 20}
      cnc:
        streams: [{url: "rtsp://root:''${CORVETTE_RTSP_PASSWORD}@cam7.int.leighhack.org:554/stream=0", roles: [record, detect]}]
        decode: true
        hwaccel: vaapi
        mobilenet: true
        motion: {contour_area: 20}
      cam8:
        streams: [{url: "rtsp://thingino:thingino@cam8.int.leighhack.org:554/ch0", roles: [record, detect]}]
        decode: true
        hwaccel: vaapi
        mobilenet: true
        motion: {contour_area: 20}
  '';

  # corvette reads the pinned model from the directory that holds the YAML it is
  # handed: `config_dir` in bins/corvette-nvr/src/lib.rs is `path.parent()`, and
  # `read` in crates/corvette-inference/src/model.rs opens the file with NOFOLLOW
  # and refuses it unless its sha256 equals the pinned
  # `138a58d0bf37fa48f86669c0978f8b60fdd465942bbd17faf9ff750f75a1c432`. A
  # `writeText` alone puts the YAML in a store directory with nothing beside it,
  # which is the receipt for this unit's first activation: `Cannot start
  # recording: cannot load pinned mobilenet.tflite`, five restarts, then
  # `start-limit-hit`, an activation exit 4 and a rollback. So the config and the
  # model are built as one directory, the model being the same reviewed fixture the
  # upstream tests use, taken from the pinned tree — nothing is downloaded at boot.
  # corvette confines every storage path to the directory holding the YAML it was
  # given: `child()` in bins/corvette-nvr/src/recording.rs runs it through
  # `confine_relative_path` (crates/corvette-security/src/path_guard.rs), which
  # refuses an absolute path outright — the second activation of this unit died with
  # "cannot open recording storage" for exactly that reason. So `storage.directory`
  # is relative, and the unit places the config and the pinned model in its
  # StateDirectory before it starts, which makes "recordings" real and writable.
  #
  # The model is the same reviewed fixture the upstream tests use, taken from the
  # pinned tree: nothing is downloaded at boot, and `read` in
  # crates/corvette-inference/src/model.rs opens it with NOFOLLOW and refuses it
  # unless the sha256 matches the pinned
  # `138a58d0bf37fa48f86669c0978f8b60fdd465942bbd17faf9ff750f75a1c432`. The first
  # activation failed with "cannot load pinned mobilenet.tflite" because
  # `writeText` alone leaves the YAML in a store directory with nothing beside it.
  bundle = pkgs.runCommand "corvette-shadow-config" {} ''
    mkdir -p $out
    cp ${configFile} $out/corvette-shadow.yaml
    cp ${corvetteSrc}/crates/corvette-inference/fixtures/coral/mobilenet.tflite $out/mobilenet.tflite
    test -f $out/mobilenet.tflite
  '';
  stateDir = "/var/lib/corvette-shadow";

  # `cp` alone fails on the second start: the copy in the StateDirectory keeps the
  # store's read-only mode (0444), so a plain `cp` cannot reopen it and the unit's
  # control process exits 1 — measured on aibox 2026-12-20 16:13. `install` writes a
  # fresh 0644 file each start, so every activation refreshes the config from the store.
  placeConfig = pkgs.writeShellScript "corvette-shadow-place-config" ''
    ${pkgs.coreutils}/bin/install -m 0644 ${bundle}/corvette-shadow.yaml ${stateDir}/corvette-shadow.yaml
    ${pkgs.coreutils}/bin/install -m 0644 ${bundle}/mobilenet.tflite ${stateDir}/mobilenet.tflite
  '';
in {
  options.services.corvette-shadow = {
    enable = lib.mkEnableOption "the corvette-nvr shadow recorder alongside Frigate";
  };

  config = lib.mkIf cfg.enable {
    users.users.corvette-shadow = {
      isSystemUser = true;
      group = "corvette-shadow";
    };
    users.groups.corvette-shadow = {};

    sops.secrets.CORVETTE_RTSP_PASSWORD = {
      mode = "0400";
      owner = "corvette-shadow";
    };

    systemd.services.corvette-shadow = INFRA.mkNeverGiveUp {
      description = "corvette-nvr shadow recording (comparison rig for Frigate on services1)";
      wantedBy = ["multi-user.target"];
      after = ["network-online.target"];
      wants = ["network-online.target"];
      serviceConfig = {
        # VA-API needs libva and the driver mesa ships, neither of which is on this
        # box's loader path by default. Without it every camera decodes on CPU and
        # the rig is not measuring the thing it claims to measure. `pkgs.libva` is a
        # multi-output package and bare `pkgs.libva` is the -dev output, which has no
        # `lib/` at all: the runtime output is `pkgs.libva.out`.
        Environment = [
          "LD_LIBRARY_PATH=${pkgs.libva.out}/lib:${pkgs.mesa}/lib/dri"
        ];
        # The bundle is read-only in the store; corvette writes next to the config it
        # is handed. Install both halves on every start: idempotent, and it is the only
        # place the config and the model meet in a directory corvette may write in.
        ExecStartPre = ["+${placeConfig}"];
        ExecStart = "${corvette}/bin/corvette-nvr serve ${stateDir}/corvette-shadow.yaml";
        User = "corvette-shadow";
        StateDirectory = "corvette-shadow";
      };
    };
  };
}
