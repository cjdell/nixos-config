{
  config,
  lib,
  pkgs,
  ...
}:

let
  PUBLIC_KEY = "YRirpEASwCRflalTpf36W+FOfXNF+VAFcfJqkLJk8yc=";
  ENDPOINT_HOST = "62.93.176.135";
  SECRET_FILE = config.sops.secrets.wireguard_config.path;
  CONTAINERS = [
    "bittorrent"
  ];

  protonScript = pkgs.writeShellScriptBin "media-vpn" ''
    set -uo pipefail

    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        pkgs.dnsutils
        pkgs.iproute2
        pkgs.podman
        pkgs.util-linux
        pkgs.wireguard-tools
      ]
    }

    SECRET_FILE="${SECRET_FILE}"
    PUBLIC_KEY="${PUBLIC_KEY}"
    ENDPOINT_HOST="${ENDPOINT_HOST}"
    CONTAINERS="${lib.concatStringsSep " " CONTAINERS}"
    IFACE=wg1
    TABLE=100
    ENDPOINT_PORT=51820
    DATASET=/electronerds/ds-private

    # The boot unit and the timer refresh unit invoke this same script. Serialize
    # them so a refresh cannot interleave with initial namespace reconciliation.
    exec 9>/run/lock/media-vpn.lock
    flock -x 9

    if [ ! -r "$SECRET_FILE" ]; then
      echo "Proton WireGuard config secret is missing" >&2
      exit 1
    fi
    # Address and key are read from the same encrypted wg-quick config used by
    # the host interface. Remove only the key prefix: base64 private keys may
    # contain '=' padding, so splitting on '=' would truncate them.
    VPN_IP="$(awk '/^[[:space:]]*Address[[:space:]]*=/ { value=$0; sub(/^[[:space:]]*Address[[:space:]]*=[[:space:]]*/, "", value); sub(/[[:space:]]+$/, "", value); if (value !~ /:/) { print value; exit } }' "$SECRET_FILE")"
    VPN_IPV6="$(awk '/^[[:space:]]*Address[[:space:]]*=/ { value=$0; sub(/^[[:space:]]*Address[[:space:]]*=[[:space:]]*/, "", value); sub(/[[:space:]]+$/, "", value); if (value ~ /:/) { print value; exit } }' "$SECRET_FILE")"
    private_key="$(awk '/^[[:space:]]*PrivateKey[[:space:]]*=/ { value=$0; sub(/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*/, "", value); sub(/[[:space:]]+$/, "", value); print value; exit }' "$SECRET_FILE")"
    if [ -z "$private_key" ] || [ -z "$VPN_IP" ]; then
      echo "Proton WireGuard config has no usable private key/address" >&2
      exit 1
    fi
    if ! mountpoint -q "$DATASET"; then
      echo "Colin's private dataset is not mounted" >&2
      exit 1
    fi

    # The supplied Proton endpoint is numeric; never resolve it through the
    # tunnel or reuse a stale endpoint from an earlier configuration.
    endpoint_ip="$ENDPOINT_HOST"

    conf="$(mktemp /tmp/proton-wg.XXXXXX)" || exit 1
    chmod 600 "$conf"
    trap 'rm -f "$conf"' EXIT

    for CONTAINER in $CONTAINERS; do
      pid="$(podman inspect --format '{{.State.Pid}}' "$CONTAINER")" || exit 1
      if [ -z "$pid" ] || [ "$pid" = "0" ]; then
        echo "$CONTAINER container is not running" >&2
        exit 1
      fi

      ns() {
        nsenter -t "$pid" -n "$@"
      }

      # Keep the connected Podman network on main. Without this exception,
      # return traffic for published ports (including nginx -> qBittorrent) is
      # sent into the VPN instead of back to the Podman gateway.
      container_network="$(ns ip route show | awk '$2 == "dev" && $3 == "eth0" && $1 ~ /\// {print $1; exit}')" || exit 1
      if [ -z "$container_network" ]; then
        echo "Could not determine the $CONTAINER Podman network" >&2
        exit 1
      fi
      container_network6="$(ns ip -6 route show | awk '$2 == "dev" && $3 == "eth0" && $1 ~ /\// {print $1; exit}')" || true

      # Reconcile policy rules without tearing down an existing tunnel.
      # The main routing table and the host/Tailscale are untouched.
      ensure_rule() {
        pref="$1"
        expected="$2"
        shift 2
        if ! ns ip rule show | grep -E "^''${pref}:" | grep -qF "$expected"; then
          ns ip rule del pref "$pref" 2>/dev/null || true
          ns ip rule add pref "$pref" "$@" || exit 1
        fi
      }

      ensure_rule6() {
        pref="$1"
        expected="$2"
        shift 2
        if ! ns ip -6 rule show | grep -E "^''${pref}:" | grep -qF "$expected"; then
          ns ip -6 rule del pref "$pref" 2>/dev/null || true
          ns ip -6 rule add pref "$pref" "$@" || exit 1
        fi
      }

      if ! ns ip link show "$IFACE" >/dev/null 2>&1; then
        ns ip route flush table "$TABLE" 2>/dev/null || true
        ns ip -6 route flush table "$TABLE" 2>/dev/null || true
        ns ip link add "$IFACE" type wireguard || exit 1
      fi
      if ! ns ip addr show dev "$IFACE" | grep -qF "$VPN_IP"; then
        ns ip addr add "$VPN_IP" dev "$IFACE" || exit 1
      fi
      if [ -n "$VPN_IPV6" ] && ! ns ip -6 addr show dev "$IFACE" | grep -qF "$VPN_IPV6"; then
        ns ip -6 addr add "$VPN_IPV6" dev "$IFACE" || exit 1
      fi
      ns ip link set "$IFACE" up || exit 1

      current_endpoint="$(ns wg show "$IFACE" 2>/dev/null | awk '/endpoint:/ {print $2; exit}')" || true
      current_peer="$(ns wg show "$IFACE" 2>/dev/null | awk '/peer:/ {print $2; exit}')" || true
      if [ "$current_endpoint" != "$endpoint_ip:$ENDPOINT_PORT" ] || [ "$current_peer" != "$PUBLIC_KEY" ]; then
        printf '[Interface]\nPrivateKey = %s\n\n[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = %s:%s\nPersistentKeepalive = 25\n' \
          "$private_key" "$PUBLIC_KEY" "$endpoint_ip" "$ENDPOINT_PORT" >"$conf"
        ns wg setconf "$IFACE" "$conf" || exit 1
      fi
      actual_endpoint="$(ns wg show "$IFACE" | awk '/endpoint:/ {print $2; exit}')" || exit 1
      actual_peer="$(ns wg show "$IFACE" | awk '/peer:/ {print $2; exit}')" || exit 1
      if [ "$actual_endpoint" != "$endpoint_ip:$ENDPOINT_PORT" ] || [ "$actual_peer" != "$PUBLIC_KEY" ]; then
        echo "$CONTAINER VPN endpoint or peer key was not applied" >&2
        exit 1
      fi

      # There is deliberately no direct-DNS exception: Proton DNS is reached
      # through wg1, and an unavailable tunnel must not fall back to main.
      # Priority 98 keeps Podman-local traffic on main; priority 99 pins the
      # WireGuard endpoint; priority 100 sends everything else through table
      # 100. The wg1 default has a lower metric than the blackhole fallback,
      # so losing the tunnel route fails hard rather than using the main route.
      # Remove the metric-100 route used by an earlier configuration so only
      # one wg1 default remains.
      ns ip route del default dev "$IFACE" table "$TABLE" metric 100 2>/dev/null || true
      ns ip route replace default dev "$IFACE" table "$TABLE" || exit 1
      ns ip route replace blackhole default table "$TABLE" metric 200 || exit 1
      # The supplied profile has no IPv6 address. Add a tunnel default only
      # when one is present; the blackhole fallback keeps IPv6 fail-closed.
      if [ -n "$VPN_IPV6" ]; then
        ns ip -6 route replace default dev "$IFACE" table "$TABLE" || exit 1
      fi
      ns ip -6 route replace blackhole default table "$TABLE" metric 200 || exit 1
      ensure_rule 98 "to $container_network lookup main" to "$container_network" lookup main
      ensure_rule 99 "to $endpoint_ip lookup main" to "$endpoint_ip/32" lookup main
      ensure_rule 100 "lookup $TABLE" lookup "$TABLE"
      if [ -n "$container_network6" ]; then
        ensure_rule6 98 "to $container_network6 lookup main" to "$container_network6" lookup main
      fi
      ensure_rule6 100 "lookup $TABLE" lookup "$TABLE"

    done
  '';
in
{
  systemd.services.media-vpn = {
    description = "Single Proton tunnel inside the shared qBittorrent namespace";
    wantedBy = [ "multi-user.target" ];
    after = [
      "podman-bittorrent.service"
    ];
    requires = [
      "podman-bittorrent.service"
    ];
    # Recreate the namespace-local tunnel when the qBittorrent unit is restarted.
    partOf = [
      "podman-bittorrent.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${protonScript}/bin/media-vpn";
      TimeoutStartSec = "60";
    };
  };

  # An active RemainAfterExit oneshot ignores another start request. Use a
  # separate refresh unit so the timer actually re-runs the reconciliation
  # script without restarting media applications or qBittorrent through Requires=.
  systemd.services.media-vpn-refresh = {
    description = "Reconcile the shared qBittorrent Proton tunnel";
    after = [ "media-vpn.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${protonScript}/bin/media-vpn";
      TimeoutStartSec = "60";
    };
  };

  # Keep scheduled refreshes out of the 00:00-08:00 quiet hours.
  systemd.timers.media-vpn-refresh = {
    description = "Refresh the single qBittorrent Proton tunnel";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      Unit = "media-vpn-refresh.service";
      OnCalendar = "*-*-* 08..23:0/5";
      Persistent = true;
    };
  };
}
