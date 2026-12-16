# MODULE — machine module for `gw`: the pager that posts the UPS state to the network's alert channel.
#
# `wall` reaches a terminal, and an empty building reads no terminal. `docs/follow-ups.md` has the item: no notice written by `./ups.nix` has been read by a person who was not at a keyboard. So each notice has a second audience, and the same words. The dispatcher composes one text, `ups-notice.service` puts it on the terminals, and this unit puts it in the channel. Nothing here writes a second version of a message that can disagree with the first.
#
# §3b of `docs/ups-and-fleet-shutdown.md` owns why this is a unit rather than a gatus row, why it uses the webhook rather than the bot token, and why it is a shell unit rather than a crate. The two rules that decide when it speaks are there too, and they are why this script is short: post a state once, until the state changes, and write the stamp only when Slack accepted the message, so a post that failed is still owed.
#
# `command -v` finds the crate here, because the package is `./ups.nix`'s. A second `CRANE.crate` call in this file would be a second derivation expression for one crate, and rule 2 is about copies: a unit's `PATH` is the system package set, so `command -v` answers for what is installed. Every other tool is an absolute store path, as `./ra-watch.nix` does, because a unit's `PATH` is not the login shell's.
{
  config,
  pkgs,
  lib,
  ...
}: let
  DATA = import ./ups-events-data.nix;

  # The event a reading stands for when the run has no event to read, because a timer run has none.
  # `crates/ups-watchdog` answers `unknown` with a bare `--` rather than a word (its README has the
  # trap), and `status` is the only place the verdict is decided: NUT's status grammar stays in
  # `crates/ups-watchdog/src/plan.rs` and cannot be re-implemented wrongly on the router.
  codeEvent = {
    battery = "apc-observing";
    mains = "apc-restored";
    unknown = "apc-comm-lost";
  };

  # Seconds for one `upsc` and one webhook. Bounded in the script as well as by the unit, because a
  # hang has to be the answer rather than a timeout (rule 11), and this runs on the box that answers
  # DNS for the network.
  pagerTimeout = 15;

  # The flags `status` needs. This is the whole reach of the pager: one UPS variable, one `upsc`, and
  # one webhook path. No ssh, no identity file, no host list — the pager tells nobody in the building,
  # and it must not be able to.
  pagerFlags = [
    "--ups"
    "${DATA.upsName}@localhost"
    "--upsc-bin"
    "${config.power.ups.package}/bin/upsc"
    "--status-timeout"
    (toString pagerTimeout)
  ];

  # Kept as a string for the same reason `cmdscript` is: an assertion compares it with the event
  # names, and a comparison that read a derivation would build it on this box (rule 10).
  pagerText = ''
        #!${pkgs.runtimeShell} $@
        set -u
        # The curl config holds the webhook URL, so nothing the pager writes is group-readable and the URL
        # never reaches a process listing (`./ra-watch.nix`'s shape, for the same reason).
        umask 077
        CO=${pkgs.coreutils}/bin
        GREP=${pkgs.gnugrep}/bin/grep
        JQ=${pkgs.jq}/bin/jq
        CURL=${pkgs.curl}/bin/curl
        CAT=$CO/cat
        CAT2=${pkgs.systemd}/bin/systemd-cat
        STATE=${DATA.eventDir}
        STAMP=${DATA.stampDir}/posted
        SECRET=/run/secrets/slack_url
        limit=${toString pagerTimeout}
        # The absolute system path, not `command -v`. The first deployed version used `command -v`, and the
        # unit's `PATH` does not carry `/run/current-system/sw/bin`, so `$WD` was empty and `timeout` died
        # with 127 (`command not found`): every reading answered `unknown` — measured 2026-12-16, the
        # `Reading: -- … (exit 127)` lines in the channel. `environment.systemPackages` puts the crate
        # here, and the same reasoning as `./ups.nix`'s units applies: an absolute store path, because a
        # unit's PATH is not the login shell's.
        WD=/run/current-system/sw/bin/ups-watchdog

        # A run that finds no marker in `$STATE` is the first run in this boot. That is the fact the message
        # has to carry: the pager did not see the moment of the change, so the change is *between the last
        # state it posted and this reading*, and the pager says which of the two it is serving (rule 31).
        firstRun=0
        [ -e "$STATE/seen" ] || firstRun=1
        $CO/mkdir -p "$STATE"
        $CO/mkdir -p ${DATA.stampDir}
        $CO/touch "$STATE/seen"

        # 1. the reading, from the program that owns the grammar. Every wait is bounded here as well as by
        # the unit, because this runs during an outage on the box that answers DNS for the network (rule 11).
        out=$($CO/timeout "$limit" "$WD" status ${lib.escapeShellArgs pagerFlags} 2>/dev/null)
        rc=$?
        kind=unknown
        case "$rc" in
          0) kind=battery ;;
          10) kind=mains ;;
        esac

        # The message carries the state and four numbers, not the whole variable list. `status` prints every
        # variable the driver reports, and a channel post with 50 of them is not a state. These are the four
        # that answer "is the AC power up, and how long is left": the status, the charge, the runtime, and the
        # input voltage.
        parsed=$($GREP '^-- parsed:' <<<"$out")
        st=$($GREP '^ups.status: ' <<<"$out")
        ch=$($GREP '^battery.charge: ' <<<"$out")
        rt=$($GREP '^battery.runtime: ' <<<"$out")
        iv=$($GREP '^input.voltage: ' <<<"$out")
        if [ -z "$parsed" ]; then parsed="--"; fi

        # 2. the event this run answers: the one the dispatcher wrote, or the one this reading stands for.
        event=""
        if [ -r "$STATE/event" ]; then event=$($CAT "$STATE/event"); fi
        if [ -z "$event" ]; then
          case "$kind" in
            battery) event=${codeEvent.battery} ;;
            mains) event=${codeEvent.mains} ;;
            *) event=${codeEvent.unknown} ;;
          esac
        fi

        # 3. the stamp: `kind|event|when`, in the one place that survives a boot.
        lastKind=""; lastEvent=""; lastAt=""
        if [ -r "$STAMP" ]; then IFS='|' read -r lastKind lastEvent lastAt < "$STAMP"; fi

        # 4. the two rules, in the order that keeps a wobble from re-posting: state first, then event.
        if [ -n "$lastKind" ] && [ "$lastKind" = "$kind" ] && [ "$lastEvent" = "$event" ]; then
          printf '%s\n' "$event ($kind) is the state this pager already posted at $lastAt: nothing is posted" \
            | $CAT2 -t ups-alert -p info
          exit 0
        fi

        now=$($CO/date -u '+%Y-%m-%dT%H:%M:%SZ')
        head="UPS on gw: $kind."
        why=""
        if [ -n "$lastKind" ]; then
          why="Changed from $lastKind ($lastEvent), posted at $lastAt."
        else
          why="Nothing has been posted by this pager before."
        fi
        if [ "$firstRun" = 1 ]; then
          why="$why The pager has not run in this boot before this reading, so the change is between the last post and $now: the instant is not measured. This box was off, or the pager could not reach Slack."
        fi
        line="Reading: $parsed. $st. $ch. $rt. $iv (exit $rc), taken at $now."
        body=""
        if [ -r "$STATE/notice" ]; then body=$($CAT "$STATE/notice"); fi

        # Real newlines, not backslash-n: `printf '%s'` does not expand an escape, so a message built with
        # `\n` in it would reach the channel and the journal with the letters `\n` in it.
        msg="$head
    $why
    $line"
        if [ -n "$body" ]; then
          msg="$msg

    $body"
        fi
        msg="$msg
    machines/gw/ups-alert.nix — docs/ups-and-fleet-shutdown.md §3b"

        # The journal gets the message first: red on this box is seen by nobody (no Alertmanager receiver),
        # so the journal is the record when the webhook is the half that failed.
        printf '%s\n' "$msg" | $CAT2 -t ups-alert -p warning

        if [ "''${1:-}" = "dry-run" ]; then
          printf '%s\n' "dry-run: the message above, posted nowhere"
          exit 0
        fi

        if [ ! -r "$SECRET" ]; then
          printf '%s\n' "note — $SECRET is unreadable, so nothing was posted" | $CAT2 -t ups-alert -p err
          exit 30
        fi

        conf="$STATE/curl.conf"
        payload="$STATE/payload.json"
        # `jq -Rs` is the only writer of the JSON here, so a newline or a quote in the message cannot break
        # it. Every Slack answer is HTTP 200, so the body is the only status (docs/camera-slack-feed.md).
        # The body's shape is measured, not assumed: an *incoming webhook* answers the plain text `ok`, while
        # the bot API answers `{"ok":true}`. The first deployed version required `"ok":true`, called every
        # accepted post a failure, never wrote the stamp, and re-posted the same state from the timer every
        # two minutes — the spam this fixes. Accept both shapes; refuse anything else.
        printf '%s\n' "$msg" | $JQ -Rs '{"text": .}' > "$payload"
        printf 'url = "%s"\n' "$($CAT "$SECRET")" > "$conf"
        resp=$($CURL -sS -m "$limit" -K "$conf" -H 'Content-Type: application/json' --data-binary "@$payload" 2>&1)
        $CO/rm -f "$conf" "$payload"
        accepted=0
        case "$resp" in
          ok) accepted=1 ;;
          *'"ok":true'*) accepted=1 ;;
        esac
        if [ "$accepted" = 0 ]; then
          printf '%s\n' "note — the webhook did not accept the message: $resp. The stamp is not written, so the next run posts it again." \
            | $CAT2 -t ups-alert -p err
          exit 30
        fi

        printf '%s\n' "$kind|$event|$now" > "$STAMP"
        printf '%s\n' "posted $kind ($event) at $now" | $CAT2 -t ups-alert -p info
        exit 0
  '';

  pagerScript = pkgs.writeShellScript "ups-alert" pagerText;
in {
  assertions = [
    {
      # The seam rule 24 argues for, in the shape this table can be checked: a code table that names an
      # event `events` does not have posts a state under a word nothing agreed to.
      assertion = builtins.all (n: builtins.elem n (builtins.attrNames DATA.events)) (builtins.attrValues codeEvent);
      message = ''machines/gw/ups-alert.nix: `codeEvent` names ${builtins.toJSON (builtins.attrValues codeEvent)}, and ${builtins.toJSON (builtins.filter (n: !(builtins.elem n (builtins.attrNames DATA.events))) (builtins.attrValues codeEvent))} is not a key of `machines/gw/ups-events-data.nix`'s `events`.'';
    }
    {
      # The path must be the one sops renders. `machines/gw/sops.nix` lists `slack_url` in
      # `config.infra.buildTimeSecrets` and defines the secret, so this refuses a pager pointed at a
      # name nothing renders.
      assertion = builtins.elem "slack_url" (builtins.attrNames config.sops.secrets);
      message = ''machines/gw/ups-alert.nix: the pager reads /run/secrets/slack_url, and `config.sops.secrets` has no such entry on this box. The pager posts nothing, and no message says so until a run fails.'';
    }
    {
      # Alerting must never be a dependency of anything that powers a machine off. The failure this
      # refuses is the one the whole feature exists to prevent: a pager that cannot be dialled stopping a
      # write-cache flush. Nothing `WantedBy`s the pager either — the dispatcher, the timer and a person
      # start it, and that is the whole interface (`docs/follow-ups.md`).
      assertion =
        (config.systemd.services.${DATA.unit}.wantedBy or [])
        == []
        && builtins.all (
          n: let
            d = (config.systemd.services.${n}.wants or []) ++ (config.systemd.services.${n}.requires or []);
          in
            !(builtins.elem "${DATA.unit}.service" d)
        )
        (builtins.attrNames config.systemd.services);
      message = ''machines/gw/ups-alert.nix: some unit wants or requires ${DATA.unit}.service, or the pager has a `wantedBy`. Alerting must not be a dependency of the shutdown path, and a Slack post that fails must not stop `sync`.'';
    }
  ];

  # The pager's state directory is the only path in this feature that survives a boot, so the stamp is
  # still there after one. 0750 root:root: the stamp is not a secret, but it is the record of what the
  # pager already delivered, and a second writer would make it a lie.
  systemd.tmpfiles.rules = ["d ${DATA.stampDir} 0750 root root -"];

  # No `WantedBy`, for the same reason as `./ups.nix`'s two units: a pager started at boot would post a
  # state every boot, and the stamp is what makes a quiet boot silent. The timer is the half that catches
  # what the event path could not deliver, and `OnBootSec` is not decoration — see `./ra-watch.nix`'s
  # "The watcher's own failure mode": a unit that has never run in this boot has no
  # `InactiveEnterTimestamp` for `OnUnitInactiveSec` to measure from, so that directive contributes no
  # elapse point and the timer sits at `infinity`. Boot is the base that always exists, so both
  # directives are here.
  #
  # Not wrapped in `INFRA.mkNeverGiveUp`: systemd refuses `Restart` on a `Type=oneshot` unit outright
  # (`bad-setting`, measured on aibox on 2026-12-05), and the timer is the retry. A failed post leaves the
  # unit red, which is how a pager that cannot be dialled stays visible, and the stamp is not written on a
  # failure, so the message is still owed.
  systemd.services.${DATA.unit} = {
    description = "UPS: post a state this pager has not posted, through the network's Slack webhook";
    documentation = ["https://github.com/leigh-hackspace/infrastructure-nix-flake/blob/main/docs/ups-and-fleet-shutdown.md"];
    serviceConfig = {
      Type = "oneshot";
      # Root, because `/run/secrets/slack_url` is `0440` in group `secrets` and this unit reads the path,
      # never a store copy of it (rule 13).
      ExecStart = "${pagerScript}";
      TimeoutStartSec = 60;
      TimeoutStopSec = 10;
    };
    unitConfig = {
      RefuseManualStart = false;
      DefaultDependencies = false;
      After = "network.target";
    };
  };

  systemd.timers.${DATA.unit} = {
    description = "Every few minutes, ask the UPS and post a state this pager has not posted";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "30s";
      OnUnitInactiveSec = "2min";
    };
  };

  # What the pager posts, as a human reads it (docs/simplified-technical-english.md). The state comes from
  # `crates/ups-watchdog status`'s exit code, and the word comes from `machines/gw/ups-events-data.nix`, so
  # the sentence and the name cannot disagree. `just ups-alert-status` runs this same script with `dry-run`,
  # and that is how the lines below were read on 2026-12-16.
  #
  # | exit | the pager calls it | what a reader sees |
  # | --- | --- | --- |
  # | `0` | `battery` | `UPS on gw: battery.` then `Changed from mains (apc-restored), posted at <stamp>.` then `Reading: -- parsed: battery (status OB) (exit 0). ups.status: OB. battery.charge: 60. battery.runtime: 900. input.voltage: 0.0, taken at <now>.` |
  # | `10` | `mains` | the same three lines with `parsed: mains (status OL)`. Measured on this box on 2026-12-16: `input.voltage: 238.0`, `battery.charge: 100`, `battery.runtime: 1804` |
  # | `20` | `unknown` | `Reading: -- (exit 20) …` — the `--` is the crate's, not a word this file invents |
  #
  # A first run in a boot adds one sentence, because the pager did not see the moment of the change: the
  # change is between the last post and the reading, and the instant is not measured. Exit codes of the
  # unit itself: 0 posted or nothing owed, 30 the post failed.
  #
  # A junk post cannot be cleaned up by this app's token. Measured 2026-12-16: `chat.delete` answers
  # `cant_delete_message` and `chat.update` answers `cant_update_message` for a webhook post, even though
  # the token carries `chat:write` and `auth.test` reports the bot a member of the channel. `chat:write`
  # covers only what the bot posted *through the API*; there is no API that deletes an incoming webhook's
  # message. A human deletes them in the Slack client, one message at a time.
}
