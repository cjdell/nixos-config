{
  config,
  pkgs,
  lib,
  ...
}:

# Folding@home v8 ("Bastet") as a native systemd service — the space-heater
# deployment: fold on every CPU thread and on AMD GPUs.
#
# Why not the linuxserver.io container (common/folding-at-home.nix)? That
# image only ships Intel/NVIDIA OpenCL ICDs, so it can never see an AMD GPU;
# and nixpkgs has neither the FAH client nor a ROCm OpenCL ICD any more. The
# two pieces are therefore built from upstream binaries in common/fah-packages.nix.
#
# How the pieces fit together:
#   * fah-client dlopens libOpenCL.so.1 (ocl-icd) from LD_LIBRARY_PATH;
#     ocl-icd loads the AMD ICD from OCL_ICD_VENDORS.
#   * The GPU core (FahCore_23, a centos7 OpenMM build) ships a libstdc++
#     older than the ROCm runtime needs — the documented Navi 10+ symptom is
#     the GPU slot failing/disabling. Preloading the distro libstdc++ is the
#     declarative form of the community's "symlink the system libstdc++ over
#     the core's" fix.
#   * v8 has no slots: it uses the CPUs it is told about (`cpus`, which by
#     default reserves one core) and every GPU OpenCL enumerates.
#   * v8 keeps its state (keys, account, per-GPU settings) in a SQLite DB in
#     the data directory; the XML config file only seeds options, so the
#     client may rewrite it — hence it is installed into the state directory
#     on every start rather than referenced from the read-only store.
#   * A fresh v8 client starts PAUSED (its bundled group.json says
#     `"paused": true`; folding is a Web Control button press in the intended
#     UX). The `fah-client-unpause` oneshot sends the official `fahctl fold`
#     command once the client is listening; the un-paused state persists in
#     the DB across restarts.

let
  cfg = config.services.folding-at-home-native;
  fahPackages = import ./fah-packages.nix pkgs;

  # The provisioning script connects over loopback to the first configured
  # listen address (a wildcard bind is fine to reach that way).
  provisionAddress =
    let
      a = lib.head cfg.httpAddresses;
    in
    lib.replaceStrings [ "0.0.0.0" "[::]" ] [ "127.0.0.1" "127.0.0.1" ] a;

  # cbang config file: element name = option name.
  configXml = pkgs.writeText "fah-config.xml" (
    ''
      <config>
        <user>${lib.escapeXML cfg.userName}</user>
        <team>${toString cfg.teamNumber}</team>
        <machine-name>${lib.escapeXML cfg.machineName}</machine-name>
        <http-addresses>${lib.escapeXML (lib.concatStringsSep " " cfg.httpAddresses)}</http-addresses>
        <allow>${lib.escapeXML (lib.concatStringsSep " " cfg.allowAddresses)}</allow>
    ''
    + lib.optionalString (cfg.cpus != null) "    <cpus>${toString cfg.cpus}</cpus>\n"
    + lib.optionalString (cfg.gpuUsage != null) "    <gpu-usage>${toString cfg.gpuUsage}</gpu-usage>\n"
    + lib.optionalString (cfg.accountTokenFile != null) ''
      <account-token>@ACCOUNT_TOKEN@</account-token>
    ''
    + "  </config>\n"
  );

  installConfig = pkgs.writeShellScript "fah-install-config" (
    ''
      set -euo pipefail
      dest=/var/lib/fah-client/config.xml
    ''
    + lib.optionalString (cfg.accountTokenFile != null) ''
      sed "s|@ACCOUNT_TOKEN@|$(cat ${cfg.accountTokenFile})|" ${configXml} >"$dest"
    ''
    + lib.optionalString (cfg.accountTokenFile == null) ''
      cat ${configXml} >"$dest"
    ''
    + ''
      chown fah:fah "$dest"
      chmod 0600 "$dest"
    ''
  );
in
{
  options.services.folding-at-home-native = {
    enable = lib.mkEnableOption ''
      Folding@home v8 client as a native systemd service, folding on CPU
      threads and on AMD GPUs via a bundled ROCm 6.4.3 OpenCL runtime
    '';

    userName = lib.mkOption {
      type = lib.types.str;
      default = "Anonymous";
      description = "Folding@home donor name.";
    };

    teamNumber = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = "Team number to fold for (0 = no team).";
    };

    machineName = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = "Machine name reported to the Folding@home account service.";
    };

    cpus = lib.mkOption {
      type = with lib.types; nullOr (ints.between 0 4096);
      default = null;
      description = ''
        Number of CPU threads to fold on. The client default reserves one
        core for the system; set it to the full thread count for a machine
        that exists to make heat. 0 disables CPU slots entirely — the GPU
        folds alone while the CPUs are on other duty (a footage render).
      '';
    };

    gpuUsage = lib.mkOption {
      type = with lib.types; nullOr (ints.between 0 100);
      default = null;
      example = 50;
      description = ''
        Percent of the time the GPU slot folds (v8 "GPU usage" setting;
        multiples of 25 are what the GUI offers). The core interleaves
        idle windows, so it is a duty-cycle throttle on GPU wattage and
        heat — the only power knob a GeForce card without NVML power
        limits has. Null = the client default (100 %).
        Note: v8.5.6 logs "Unrecognized option 'gpu-usage'" when seeding
        from config.xml, so treat it as inert on new clients and use
        {option}`services.folding-at-home-native.enableGpu` or the panel's
        NVML cap where those work.
      '';
    };

    enableGpu = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether the boot-time configure oneshot enables the detected GPUs
        (the fah-provision default) or explicitly clears the group's GPU
        list (`--no-gpus`) so the box folds CPU-only.

        ⚠ CLEARING THE LIST IS A WEAK GUARANTEE, not a wall. It happens over
        the client's websocket API, i.e. only after fah-client is already
        running and has re-armed its slots and its queued work units from
        client.db (v8 stores BOTH in the database — there is no work/
        directory to clean), so a GPU WU can launch in the window before the
        provisioner connects. hp-z240-xeon-1240v6 proved this on 2026-11-21:
        with enableGpu=false, a boot ran a queued OpenMM WU on CUDA and killed
        the card ~2 min in. A host that must NEVER touch its GPU therefore has
        to hide the device from the process as well — `CUDA_VISIBLE_DEVICES=""`
        plus `OCL_ICD_VENDORS=/var/empty` on systemd.services.fah-client — which
        is what that host's folding-heater.nix now does; copy it from there.

        Set false on a host whose power supply cannot take GPU fold load: the
        240 W SFF brown-outs described in that host's power history were fixed
        by an enforced cap applied AFTER the display stack is up, with
        persistence mode on, and verified under load via power.draw +
        clocks_throttle_reasons — a reported power.limit is not a limit.
      '';
    };

    startDelay = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      example = "90";
      description = ''
        Shell sleep expression to wait before ExecStart, so the load step
        of spinning up every slot does not collide with the rest of boot
        (useful on boxes with marginal power supplies, where the combined
        inrush trips a brownout reset). Null = start as soon as systemd
        can.
      '';
    };

    httpAddresses = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ "127.0.0.1:7396" ];
      description = ''
        Addresses the client's Web Control/API listens on. Remote management
        through https://app.foldingathome.org works without exposing this
        (it connects out via the account token).
      '';
    };

    allowAddresses = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ "127.0.0.1" ];
      description = "Client addresses allowed to connect to the Web Control/API.";
    };

    accountTokenFile = lib.mkOption {
      type = with lib.types; nullOr path;
      default = null;
      example = lib.literalExpression "config.sops.secrets.fah_account_token.path";
      description = ''
        File containing the Folding@home account token (link this machine to
        an account). Read at activation time so the token never enters the
        Nix store or the process command line.
      '';
    };

    pauseFolding = lib.mkOption {
      type = lib.types.bool;
      # On for the whole heater fleet: these boxes exist to make heat, so the
      # fleet default is to idle them through the expensive midday window.
      default = true;
      description = ''
        Pause Folding@home during a daily expensive-electricity window
        ({option}`services.folding-at-home-native.pauseStart` to
        {option}`services.folding-at-home-native.pauseEnd`). On by default for
        every host that enables this module; set it false on a host that should
        fold around the clock.
      '';
    };

    pauseStart = lib.mkOption {
      type = lib.types.str;
      default = "10:00";
      example = "10:00";
      description = ''
        Local (system timezone, so DST-aware) time folding pauses, in the form
        systemd `OnCalendar` accepts. Inclusive: fah-client is stopped here.
      '';
    };

    pauseEnd = lib.mkOption {
      type = lib.types.str;
      default = "14:00";
      example = "14:00";
      description = ''
        Local time folding resumes (fah-client is started — unless one of
        {option}`services.folding-at-home-native.leaseGuardUnits` is active,
        in which case folding is left down rather than stealing the card
        back). Exclusive.
      '';
    };

    leaseGuardUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "llama-server.service" ];
      example = [ "llama-qwen4.service" ];
      description = ''
        Units whose `active` state means another tenant holds the GPU lease
        (`gpu-mode llm`): at the {option}`pauseEnd` edge the window leaves
        fah-client stopped rather than starting it beside a live model.
        The unit name is host-specific — the default is the `llama-server`
        lease unit, so a host whose LLM service is named differently (e.g.
        kabylakeitx-nixos' `llama-qwen4.service`) must set it here, or the
        timer starts folding mid-lease (proven 2026-12-19/20 on
        kabylakeitx-nixos: the 14:00 edge double-booked the RTX 2060 with
        llama-qwen4).
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.fah = {
      uid = 7396; # same id the container deployment uses
      group = "fah";
      isSystemUser = true;
    };
    users.groups.fah.gid = 7396;

    systemd.services.fah-client = {
      description = "Folding@home client (v8)";
      documentation = [
        "https://foldingathome.org"
        "https://github.com/FoldingAtHome/fah-client-bastet"
      ];
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      environment = {
        OCL_ICD_VENDORS = "${fahPackages.rocm-opencl}/etc/OpenCL/vendors";
        # libOpenCL.so.1 for the client's dlopen and the GPU core; expat + zlib
        # are NEEDED by FahCore_27 itself (the client prepends the core's own
        # directory to LD_LIBRARY_PATH when spawning it).
        LD_LIBRARY_PATH = lib.makeLibraryPath [
          pkgs.ocl-icd
          pkgs.expat
          pkgs.zlib
        ];
        LD_PRELOAD = "${pkgs.stdenv.cc.cc.lib}/lib/libstdc++.so.6";
      };

      serviceConfig = {
        User = "fah";
        Group = "fah";
        # /dev/kfd (render) for HSA compute, /dev/dri (video) for the DRM node.
        SupplementaryGroups = [
          "render"
          "video"
        ];
        StateDirectory = "fah-client";
        WorkingDirectory = "/var/lib/fah-client";
        # WITH GPU FOLDING OFF: this is the wall. The env guard alone does not
        # work — FAH enumerates NVIDIA GPUs via NVML (libnvidia-ml), which
        # ignores CUDA_VISIBLE_DEVICES entirely, and it caches what it found in
        # gpus.json, so a GPU slot came back within 15 s of a start even with
        # CUDA_VISIBLE_DEVICES="" and OCL_ICD_VENDORS=/var/empty (verified
        # 2026-11-21 19:00 on hp-z240: FahCore_28 again). A private /dev with
        # DevicePolicy=closed means /dev/nvidiactl, /dev/nvidia0 and /dev/dri
        # simply do not exist for this unit and its children, so NVML cannot
        # init, no GPU is detected, and no GPU core can be spawned at all —
        # independent of client.db, gpus.json, or what the WU queue holds.
        # Only applied when GPU folding is off, so the AMD hosts (which need
        # /dev/dri and /dev/kfd) and every folding GPU host are untouched.
        PrivateDevices = !cfg.enableGpu;
        ExecStartPre = [
          "+${installConfig}"
        ]
        ++ lib.optionals (cfg.startDelay != null) [ "+${pkgs.bash}/bin/bash -c 'sleep ${cfg.startDelay}'" ];
        # --config defaults to ./config.xml, which the ExecStartPre just wrote.
        ExecStart = "${fahPackages.fah-client}/bin/fah-client";
        Restart = "always";
        RestartSec = 10;
        # A startDelay's sleep runs inside ExecStartPre, which the default
        # 90 s start timeout would otherwise kill before ExecStart.
        TimeoutStartSec = 300;
        # SIGTERM the client only: it checkpoints work units, then exits.
        # Anything left behind gets the delayed SIGKILL.
        KillMode = "mixed";
        TimeoutStopSec = 120;
        PrivateTmp = true;
        ProtectHome = true;
      };
    };

    # A fresh v8 client starts paused with every GPU disabled (its bundled
    # group.json defaults); Web Control buttons are the intended UX. This
    # oneshot sends the equivalent websocket commands: enable every supported
    # GPU in the default resource group and start folding. Idempotent, and
    # the state persists in the client DB, so it only bites on first start
    # (or after wiping /var/lib/fah-client).
    systemd.services.fah-client-configure = {
      description = "Enable GPUs and start folding on the local Folding@home client";
      wantedBy = [ "multi-user.target" ];
      after = [ "fah-client.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # The loop below must outlast cfg.startDelay (the client sleeps in
        # its own ExecStartPre before listening) AND fit inside systemd's
        # start timeout, or the "failed to configure" noise makes every
        # switch exit 4 — and on a wiped DB the client would silently stay
        # paused. Budget it by wall clock, not by attempt count: one attempt
        # costs 5-30 s depending on how the client fails (refused is
        # instant; a client that accepts and never answers, e.g. the v7
        # linuxserver container on zen3, eats two 10 s websocket timeouts
        # inside fah-provision's 15 s socket wait).
        TimeoutStartSec = "10m";
        ExecStart = pkgs.writeShellScript "fah-client-configure" ''
          set -u
          systemctl=${pkgs.systemd}/bin/systemctl
          end=$(( $(date +%s) + 480 ))
          while [ "$(date +%s)" -lt "$end" ]; do
            # Ask systemd what the client's state is, do not infer it from
            # a refused socket. fah-pause-window.service stops fah-client
            # for the whole expensive-electricity window, so a boot or a
            # switch inside that window answers connection-refused for the
            # entire budget: hp-z240-xeon-1240v6 booted at 13:12 on
            # 2026-11-15, the pause stop landed at 13:13:56, and this unit
            # then burned 6 min and failed for nothing — a failed unit that
            # every later `nixos-rebuild` reports as exit 4. "activating"
            # (in ExecStartPre, i.e. cfg.startDelay) is the wait-for-the-
            # port case; a client the window owns has nothing to configure,
            # and it folds from its own DB when it is started again.
            state=$($systemctl is-active fah-client.service)
            case "$state" in
              inactive | failed | deactivated)
                echo "fah-client is $state (pause window?); nothing to configure"
                exit 0
                ;;
            esac
            ${fahPackages.fah-provision}/bin/fah-provision ${
              lib.optionalString (!cfg.enableGpu) "--no-gpus "
            }'${provisionAddress}' && exit 0
            sleep 5
          done
          echo "fah-client did not come up; could not configure folding" >&2
          exit 1
        '';
      };
    };

    # Upstream ships this polkit rule in its .deb (for user "fah-client");
    # it lets the client honour its keep-awake setting without the
    # "Failed to prevent sleep: Access denied" exception in the log.
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.login1.inhibit-block-sleep" &&
            subject.user == "fah") {
          return polkit.Result.YES;
        }
      });
    '';

    # Daily electricity-saving window: keep fah-client stopped between
    # pauseStart and pauseEnd. A single idempotent oneshot reads the wall clock
    # and issues stop or start, so it is safe to fire on every trigger. The
    # timer fires at both edges of the window; Persistent makes a run that was
    # missed while the box was down (e.g. a reboot inside the window) fire on
    # the next activation, so the heater stays paused for the whole window
    # instead of folding all afternoon after a midday reboot.
    systemd.services."fah-pause-window" = lib.mkIf cfg.pauseFolding {
      description = "Apply the Folding@home peak-hours pause window";
      # After fah-client so that, on a boot inside the window, this stop wins
      # over the unit's own wantedBy=multi-user.target start.
      after = [ "fah-client.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = pkgs.writeShellScript "fah-pause-window" ''
          set -eu
          systemctl=${pkgs.systemd}/bin/systemctl
          # Minutes since midnight. 10# forces base-10 so a leading zero
          # ("08", "00") is never read as octal by the shell.
          now=$((10#$(date +%H) * 60 + 10#$(date +%M)))
          start='${cfg.pauseStart}'
          end='${cfg.pauseEnd}'
          s=$((10#''${start%:*} * 60 + 10#''${start#*:}))
          e=$((10#''${end%:*} * 60 + 10#''${end#*:}))
          if [ "$now" -ge "$s" ] && [ "$now" -lt "$e" ]; then
            # Pause through the Web API first, and wait for the client to
            # leave "fold". Stopping outright made v8.5.6 SIGINT the cores,
            # which never exited: the client spun `Core did not shutdown
            # gracefully, killing process` for the full TimeoutStopSec=120
            # until systemd SIGKILLed it (haswellatx 2026-12-12 10:00:03 ->
            # 10:02:03, result 'timeout') — and every reload of the WUs that
            # SIGKILL left in the DB then folded zero progress steps for the
            # next 26 h. A client paused via its own API shuts the slots down
            # itself (`Machine state pause`), so the stop finds it idle.
            # Best effort: unreachable or unresponsive here is not a reason
            # to skip the stop — the unit's KillMode=mixed stays the backstop.
            if systemctl is-active --quiet fah-client.service; then
              ${fahPackages.fah-pause}/bin/fah-pause '${provisionAddress}' \
                || echo "fah-pause did not confirm; stopping anyway" >&2
            fi
            systemctl stop fah-client.service
          else
            # Lease guard: an active lease unit means gpu-mode llm owns the
            # card, so leave fah-client stopped rather than start it beside
            # a live model. Which unit spells "lease live" is host-specific
            # (cfg.leaseGuardUnits — llama-server.service is only zen3's
            # name, and a missing unit simply reads inactive).
            lease=""
            for unit in ${lib.escapeShellArgs cfg.leaseGuardUnits}; do
              if $systemctl is-active --quiet "$unit"; then
                lease="$unit"
                break
              fi
            done
            if [ -n "$lease" ]; then
              echo "fah-client left stopped: $lease (gpu-mode llm) is active"
            else
              systemctl start fah-client.service
            fi
          fi
        '';
      };
    };
    systemd.timers."fah-pause-window" = lib.mkIf cfg.pauseFolding {
      description = "Trigger the Folding@home pause window at its edges (${cfg.pauseStart}-${cfg.pauseEnd})";
      wantedBy = [ "timers.target" ];
      # Same-stem units are connected only by systemd's implicit Wants; state it
      # explicitly so the trigger is visible in the rendered timer.
      wants = [ "fah-pause-window.service" ];
      timerConfig = {
        OnCalendar = [
          cfg.pauseStart
          cfg.pauseEnd
        ];
        Persistent = true;
      };
    };
  };
}
