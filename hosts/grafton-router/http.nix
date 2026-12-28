{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (import ../../utils/convert.nix { inherit lib; }) convertToEnvFile;

  nginxSsoConfig = import ../../utils/nginx-sso-config.nix { inherit config lib; };

  route53DynamicDnsService = import ../../utils/r53-ddns.nix { inherit pkgs route53Creds; };

  route53Creds = config.sops.templates."route-53-creds.env".path;

  cdRoute53ZoneConfig = {
    hostname = "home";
    domain = "chrisdell.info";
    zone = "Z02538421F5QYV4YUE5Q";
  };

  # The public LLM alias is a separate Route 53 record. The existing dynamic-
  # DNS service is keyed by zone, so give this one a distinct systemd name.
  llmRoute53ZoneConfig = cdRoute53ZoneConfig // {
    hostname = "llm";
    name = "r53-ddns-llm-chrisdell";
  };

  jsbRoute53ZoneConfig = {
    hostname = "server";
    domain = "jacksballard.com";
    zone = "Z06352112VJ8S75EICBMU";
  };
in
{
  imports = [
    (route53DynamicDnsService cdRoute53ZoneConfig)
    (route53DynamicDnsService llmRoute53ZoneConfig)
    (route53DynamicDnsService jsbRoute53ZoneConfig)
  ];

  sops.templates."route-53-creds.env".content = convertToEnvFile {
    AWS_REGION = "us-east-1";
    AWS_ACCESS_KEY_ID = "AKIAW5QXYEAMOAWTXW4P";
    AWS_SECRET_ACCESS_KEY = "${config.sops.placeholder.aws_access_key_secret}";
  };

  sops.templates."nginx-sso-config".content = nginxSsoConfig;

  # Use DNS based challenge to acquire SSL certificates. Works even if NGINX is down.
  security.acme = {
    acceptTerms = true;

    defaults = {
      dnsProvider = "route53";
      dnsAuthoritativePropagationCheck = true;
      dnsRecursivePropagationCheck = false;
      email = "me@chrisdell.info"; # Your email for Let's Encrypt notifications
      # server = "https://acme-staging-v02.api.letsencrypt.org/directory";

      # 26.11 lego checks propagation through recursive resolvers first; our
      # Route53 zones have the default 86400s SOA negative-TTL, so a single
      # premature lookup (TXT not yet visible, name never existed) pins
      # NXDOMAIN on some resolver for a day and the order times out.
      # Checking against the authoritative NSes (like acme-dns-01-cli used to
      # pre-lego) is cache-free and sufficient: Route53 applies changes across
      # its NS set in ~2s. The NixOS module adds the matching lego flag from
      # dnsRecursivePropagationCheck = false above.
    };

    # Certs stored in /var/lib/acme
    certs = {
      "chrisdell.info" = {
        environmentFile = route53Creds;
        group = config.services.nginx.group; # Ensure nginx can access the certificates
        extraDomainNames = [
          "*.chrisdell.info"
          "*.home.chrisdell.info"
          "*.rustagon.chrisdell.info"
          "rustagon.com"
          "*.rustagon.com"
        ];
      };

      "jacksballard.com" = {
        environmentFile = route53Creds;
        group = config.services.nginx.group; # Ensure nginx can access the certificates
        extraDomainNames = [
          "*.jacksballard.com"
        ];
      };

      # Restored on N100-NAS (hosts/N100-NAS/christcentralpreston.nix) from the
      # 2026-10-21 web.chrisdell.info backup; zone lives in the same Route53
      # account as the others above.
      "christcentralpreston.co.uk" = {
        environmentFile = route53Creds;
        group = config.services.nginx.group;
        extraDomainNames = [
          "www.christcentralpreston.co.uk"
        ];
      };
    };
  };

  # The nixpkgs nginx module sandboxes the service with ProtectHome=true,
  # which masks /home. Relax to read-only so the workers can serve the static
  # portfolio site from /home/cjdell/Projects/Portfolio-Website (jacksballard.com).
  systemd.services.nginx.serviceConfig.ProtectHome = "read-only";

  # journalctl -u nginx-sso -f
  systemd.services.nginx-sso = {
    description = "NGINX SSO";

    # Ensure the service is started at boot
    wantedBy = [ "multi-user.target" ];

    serviceConfig = {
      ExecStart = "${pkgs.nginx-sso}/bin/nginx-sso --frontend-dir=${pkgs.nginx-sso}/share/frontend -c ${
        config.sops.templates."nginx-sso-config".path
      }";
      Restart = "always";
      RestartSec = 5;
    };
  };

  notifications.gateway = {
    enable = true;
    port = 8888;
    # notifyUrl = "http://192.168.49.1:8123/api/services/notify/mobile_app_oneplus_7t_pro";
    notifyUrl = "http://192.168.49.1:8123/api/services/notify/mobile_app_pixel_8_pro";
    payloadFormat = "home_assistant";
    headerFile = "${config.sops.secrets.home_assistant_header.path}";
  };

  # NGINX is configured to use pre-existing certificates acquired by the ACME client
  services.nginx = {
    enable = true;

    # The SSO helper intentionally uses `if` for asset redirects and sets the
    # service worker's Content-Type with `add_header`. Keep gixy enabled for
    # everything else, but do not reject those two established patterns.
    checkConfig.skips = [
      "default_server_flag"
      "try_files_is_evil_too"
      "proxy_buffering_off"
      "ssl_ecdh_curve"
      "add_header_content_type"
      "if_is_evil"
    ];

    virtualHosts = {
      "nginx-sso.home.chrisdell.info" = {
        useACMEHost = "chrisdell.info";
        forceSSL = true;

        locations."/" = {
          proxyPass = "http://127.0.0.1:8082";
          recommendedProxySettings = true;
        };
      };

      "files.home.chrisdell.info" = {
        useACMEHost = "chrisdell.info";
        forceSSL = true;

        locations."/" = {
          root = "/files";
        };
      };

      # curl -X POST https://notify.home.chrisdell.info -H 'Content-Type: application/json' -d '{"message":"Hello World!","title":"Notification Test"}'
      "notify.home.chrisdell.info" = {
        useACMEHost = "chrisdell.info";
        forceSSL = true;

        locations."/" = {
          proxyPass = "http://127.0.0.1:8888";
          recommendedProxySettings = true;
        };
      };

      "grafana.home.chrisdell.info" = {
        useACMEHost = "chrisdell.info";
        forceSSL = true;

        locations."/" = {
          proxyPass = "http://192.168.49.22:3000";
          recommendedProxySettings = true;
          proxyWebsockets = true;
        };
      };

      "filebrowser.home.chrisdell.info" = {
        useACMEHost = "chrisdell.info";
        forceSSL = true;

        locations."/" = {
          proxyPass = "http://192.168.49.22:8002";
          recommendedProxySettings = true;
          proxyWebsockets = true;

          extraConfig = ''
            client_max_body_size 100M;
          '';
        };
      };

      # Silo media server on N100-NAS (hosts/N100-NAS/silo.nix). HTTPS here is
      # load-bearing, not cosmetic: Kanidm refuses plain-http redirect URIs,
      # so the OIDC sign-in plugin only works via this vhost.
      "silo.home.chrisdell.info" = {
        useACMEHost = "chrisdell.info";
        forceSSL = true;

        locations."/" = {
          proxyPass = "http://192.168.49.22:8090";
          recommendedProxySettings = true;
          proxyWebsockets = true;
        };
      };

      # christcentralpreston.co.uk — Concrete CMS site on N100-NAS
      # (hosts/N100-NAS/christcentralpreston.nix). The N100 vhost 301s the
      # bare domain to www and honours X-Forwarded-Proto (set below via
      # recommendedProxySettings) when talking to PHP-FPM.
      "christcentralpreston.co.uk" = {
        useACMEHost = "christcentralpreston.co.uk";
        forceSSL = true;
        serverAliases = [ "www.christcentralpreston.co.uk" ];

        locations."/" = {
          proxyPass = "http://192.168.49.22:80";
          recommendedProxySettings = true;

          extraConfig = ''
            client_max_body_size 64M;
          '';
        };
      };
    };
  };
}
