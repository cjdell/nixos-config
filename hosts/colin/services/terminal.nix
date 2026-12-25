# Web terminal (ttyd + xterm.js) at https://terminal.electronerds.com
#
# Dual-gated:
#   1. Network range: nginx server-level `allow <TRUSTED_RANGES>; deny all;`
#      (Grafton static IPv4, LAN, tailnet and Yggdrasil) — out-of-range
#      clients get a bare 403 BEFORE any auth redirect (catch403 = false so
#      error_page doesn't bounce the deny into a /login redirect loop).
#   2. OIDC: standard mkSSOVirtualHost front-auth (nginx-sso -> kanidm).
#
# Session survival (mosh-like resume): ttyd spawns `tmux -L ttyd new -A -s web`,
# so a dropped websocket (Wi-Fi blip, laptop sleep) never kills running apps —
# the dedicated tmux server keeps the session and the next page load re-attaches.
# KillMode=process stops systemd from SIGTERM-ing the tmux server when the
# ttyd unit itself is restarted (nixos-rebuild).
#
# Runs as cjdell with `bash -l` -> login shell, starting in the nixos-config
# repo (new sessions, windows AND panes).
{
  pkgs,
  lib,
  config,
  ...
}:
let
  constants = import ../constants.nix;
  mkSSOVirtualHost = import ../utils/nginx-sso-helper.nix;
  PORT = 7681;
  REPO_DIR = "${config.users.users.cjdell.home}/nixos-config";

  # Required client paths: Grafton's static IPv4, LAN (IPv4 + its delegated
  # IPv6 /64), tailnet (IPv4 + IPv6), and the Yggdrasil overlay. This is
  # deliberately broader than stremio.nix's private-range-only API gate.
  TRUSTED_RANGES = [
    "51.148.168.145/32"
    "192.168.0.0/16"
    "10.0.0.0/8"
    "100.64.0.0/10"
    "2a02:8010:6680:49::/64"
    "fd7a:115c:a1e0::/48"
    "200::/7"
  ];
in
{
  services.ttyd = {
    enable = true;
    user = "cjdell";
    writeable = true;
    interface = "127.0.0.1"; # only reachable via the nginx vhost
    port = PORT;

    # Dedicated -L ttyd socket avoids inheriting another terminal's environment;
    # `bash -l` gives a login shell like SSH and `-c` starts the session in the
    # repo (WorkingDirectory below makes the tmux SERVER start there too, which
    # is what every later window/pane actually inherits).
    entrypoint = [
      "${pkgs.tmux}/bin/tmux"
      "-f"
      "${../terminal/tmux.conf}"
      "-L"
      "ttyd"
      "new-session"
      "-A"
      "-s"
      "web"
      "-c"
      REPO_DIR
      "${pkgs.bash}/bin/bash"
      "-l"
    ];

    checkOrigin = true; # reject cross-origin websocket handshakes
    terminalType = "xterm-256color"; # full colour palette; xterm.js does truecolor + emoji + mouse

    clientOptions = {
      fontSize = "14";
      fontFamily = "monospace";
      cursorBlink = "true";
      scrollback = "10000";
      titleFixed = "Colin Terminal";
    };
  };

  # ttyd is an interactive login shell, not a minimal system service. Use the
  # normal NixOS profile and setuid wrappers so tools such as curl, git and
  # sudo resolve just as they do in SSH. The store's sudo binary is nosuid;
  # /run/wrappers/bin/sudo is the usable entry point. Preserve the service's
  # default package paths after the interactive paths.
  systemd.services.ttyd.environment.PATH = lib.mkForce (
    "/run/wrappers/bin:/run/current-system/sw/bin:/run/current-system/sw/sbin:"
    + lib.makeBinPath config.systemd.services.ttyd.path
  );

  # tmux 3.8 has no `default-cwd` option: every window/pane created later
  # inherits the tmux SERVER's own cwd (`/` under systemd's default
  # WorkingDirectory), and `new-session -A` ignores its command + `-c` on an
  # existing session — so the old `cd <repo> && exec bash -l` pane command could
  # never fix new shells landing on `/`. WorkingDirectory is the only lever;
  # `kill-server` (or a reboot) applies it to a server started by an older
  # generation.
  systemd.services.ttyd.serviceConfig.WorkingDirectory = lib.mkForce REPO_DIR;
  # Keep the tmux server (and everything running inside it) alive across
  # ttyd unit restarts. The upstream script launches ttyd as a child of bash,
  # so KillMode=process alone would kill only the wrapper and leave ttyd holding
  # :7681. Stop that direct child explicitly; the daemonized tmux server is not
  # its child and therefore survives with the "web" session and running apps.
  systemd.services.ttyd.serviceConfig.KillMode = lib.mkForce "process";
  systemd.services.ttyd.serviceConfig.ExecStop = lib.mkForce (
    pkgs.writeShellScript "ttyd-stop-child" ''
      ${pkgs.procps}/bin/pkill -TERM -P "$MAINPID" || true
    ''
  );
  systemd.services.ttyd.serviceConfig.Restart = lib.mkForce "always";
  systemd.services.ttyd.serviceConfig.RestartSec = 1;

  services.nginx.virtualHosts."terminal.${constants.BASE_DOMAIN}" = mkSSOVirtualHost {
    proxyPass = "http://127.0.0.1:${toString PORT}";
    catch403 = false; # range-denied clients must see 403, not a /login loop

    # The helper's server-level `proxy_read_timeout 300` applies to the
    # websocket too: a quiet prompt (reading, thinking, long compile with no
    # output) idles the tunnel for >5 min and nginx closes it — ttyd then shows
    # "connection closed, refresh the page". Location-level directives win over
    # the server block, so raise both directions to 1 hour. The tmux server
    # already survives drops (KillMode=process), so this is about avoiding the
    # banner, not rescuing the session.
    extraLocationConfig = ''
      proxy_read_timeout 3600s;
      proxy_send_timeout 3600s;

      # tmux 3.8 defaults to mouse mode, so a drag selects in tmux rather than
      # in xterm.js. tmux emits OSC 52 for that selection, but the packaged
      # ttyd 1.7.7 frontend has no OSC 52 handler. Inject a small bridge into
      # the stock HTML response instead of replacing its large minified bundle.
      # The bridge also provides a click-to-copy fallback for browsers that
      # require a user gesture for clipboard writes.
      proxy_set_header Accept-Encoding "";
      # Flatten the JavaScript to one line: the NixOS nginx config formatter
      # cannot preserve a multiline quoted sub_filter replacement.
      sub_filter '</body>' '<script>${
        lib.replaceStrings [ "\n" ] [ " " ] (builtins.readFile ../terminal/clipboard.js)
      }</script></body>';
    '';

    extraServerConfig = ''
      # Privileged network gate (Grafton static IPv4, LAN, Tailnet and Ygg).
      # $remote_addr is the true TCP peer.
      ${lib.concatMapStringsSep "\n" (range: "allow ${range};") TRUSTED_RANGES}
      deny all;
    '';
  };
}
