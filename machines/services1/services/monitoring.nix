# MODULE — NixOS module; in this machine's module list, never read as data.
# The origin vhosts for the two observability apps that run here: Prometheus and Grafana.
#
# `gw` is the network's front door — the certificate and `nginx-sso` live there
# (`machines/gw/http.nix`) — and these are `upstream = "origin"` rows in
# `common/front-door.nix`.  Since 2026-10-17 the apps have been on this box too
# (./observability.nix): services2 keeps only strata, so these proxy to a loopback bind
# on this box rather than across the LAN.  The ports are the apps' own — 3000 Grafana,
# 9091 Prometheus — and none of them collide with anything else services1 runs
# (checked against the rendered units, not against this file).
#
# gatus's vhost went with gatus (2026-12-15, `machines/gw/gatus.nix`), and so did the
# drift guard that used to sit here.  It was always a comparison against names the
# *front door* answers, which is a fact this box can only read through another box's
# table; on `gw` it is a comparison against the vhosts that box renders itself, so it
# lives next to the runner that dials them.
{lib, ...}: let
  mkOriginVhost = import ../../../common/nginx/origin-vhost.nix {
    inherit lib;
  };
in {
  services.nginx.virtualHosts = {
    # Replaces the old grafana.int vhost in http.nix which proxied to the
    # (now superseded) Grafana on 10.3.1.30.
    "grafana.int.leighhack.org" = mkOriginVhost {
      proxyPass = "http://127.0.0.1:3000";
      websockets = true;
    };

    "prometheus.int.leighhack.org" = mkOriginVhost {
      proxyPass = "http://127.0.0.1:9091";
    };
  };
}
