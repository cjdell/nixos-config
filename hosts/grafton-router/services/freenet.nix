# Freenet's supervised, self-updating peer. The API remains bound to loopback;
# use the local dashboard or journal for diagnostics. Telemetry is opt-in.
{
  pkgs,
  inputs,
  ...
}:

let
  constants = import ../networking/constants.nix;
  system = pkgs.stdenv.hostPlatform.system;
  # The v1.0.0 package omits the build-time dependencies used by zstd-sys and
  # openssl-sys. Add them without changing the upstream source or supervisor.
  freenetPkg = inputs.freenet.packages.${system}.freenet.overrideAttrs (old: {
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.pkg-config ];
    buildInputs = (old.buildInputs or [ ]) ++ [
      pkgs.jemalloc
      pkgs.openssl
      pkgs.zstd
    ];
    env = (old.env or { }) // {
      JEMALLOC_OVERRIDE = "${pkgs.jemalloc}/lib/libjemalloc.so";
    };
  });
  freenetNodePkg = inputs.freenet.packages.${system}.freenet-node.override {
    freenet = freenetPkg;
  };
  mkSSOVirtualHost = import ../../../utils/nginx-sso-helper.nix;
  freenetVhost = mkSSOVirtualHost {
    proxyPass = "http://127.0.0.1:7509";
  };
in
{
  services.freenet-node = {
    enable = true;
    package = freenetNodePkg;
    extraArgs = [
      "--network-port"
      (toString constants.FREENET_PORT)
      # nginx forwards the public dashboard hostname to the loopback API.
      "--allowed-host"
      "freenet.home.chrisdell.info"
    ];
  };

  # LAN-only SSO-protected dashboard. The backend stays on loopback; nginx-sso
  # authenticates before proxying, including Freenet's WebSocket connections.
  # Keep allow/deny in the proxy location: server-wide rules would also cover
  # the SSO helper's harmless /sw.js and login-redirect return locations.
  services.nginx.virtualHosts."freenet.home.chrisdell.info" = freenetVhost // {
    locations = freenetVhost.locations // {
      "/" = freenetVhost.locations."/" // {
        extraConfig = freenetVhost.locations."/".extraConfig + ''
          allow ${constants.LAN_SUBNET};
          allow ${constants.LAN_IPV6_SUBNET};
          deny all;
        '';
      };
    };
  };
}
