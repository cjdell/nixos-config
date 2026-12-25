{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:

let
  constants = import ./constants.nix;
  route53Creds = config.sops.templates."route-53-creds.env".path;
  r53DDNS = import ./utils/r53-ddns.nix { inherit pkgs route53Creds; };
  nginxSsoConfig = import ./utils/nginx-sso-config.nix { inherit config lib; };
  # Kanidm access tokens expire after 15 minutes. Refresh them with the refresh
  # token issued at login and persist the rotated token in the SSO cookie.
  nginxSso = pkgs.nginx-sso.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./utils/nginx-sso-oidc-refresh.patch ];
  });
  mkSSOVirtualHost = import ./utils/nginx-sso-helper.nix;
  homeSso = mkSSOVirtualHost { proxyPass = "http://127.0.0.1:8080"; };
in
{
  imports = [
    (r53DDNS {
      hostname = "server";
      domain = "${constants.BASE_DOMAIN}";
      zone = "Z09459613U5DJIXXHIEVL";
    })
    (r53DDNS {
      hostname = "kanidm";
      domain = "${constants.BASE_DOMAIN}";
      zone = "Z09459613U5DJIXXHIEVL";
      serviceName = "r53-ddns-kanidm";
    })
    (r53DDNS {
      hostname = "nginx-sso";
      domain = "${constants.BASE_DOMAIN}";
      zone = "Z09459613U5DJIXXHIEVL";
      serviceName = "r53-ddns-nginx-sso";
    })
  ];

  sops.templates."nginx-sso-config" = {
    content = nginxSsoConfig;
    # nginx-sso has no systemd Reload= handler; restart it when the rendered
    # configuration (including rotated credentials) changes.
    restartUnits = [ "nginx-sso.service" ];
  };

  # Front-auth for every Colin web UI. Start only after Kanidm is available:
  # nginx-sso fetches its OIDC discovery document during startup.
  systemd.services.nginx-sso = {
    description = "NGINX SSO";
    wantedBy = [ "multi-user.target" ];
    after = [
      "network.target"
      "kanidm.service"
    ];
    wants = [ "kanidm.service" ];
    serviceConfig = {
      ExecStart = "${nginxSso}/bin/nginx-sso --frontend-dir=${nginxSso}/share/frontend -c ${
        config.sops.templates."nginx-sso-config".path
      }";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # Use DNS based challenge to acquire SSL certificates. Works even if NGINX is down.
  security.acme = {
    acceptTerms = true;

    defaults = {
      dnsProvider = "route53";
      dnsPropagationCheck = true;
      email = "me@chrisdell.info"; # Your email for Let's Encrypt notifications
      # server = "https://acme-staging-v02.api.letsencrypt.org/directory";
    };

    # Certs stored in /var/lib/acme
    certs = {
      "${constants.BASE_DOMAIN}" = {
        environmentFile = route53Creds;
        group = config.services.nginx.group; # Ensure nginx can access the certificates
        extraDomainNames = [
          "*.${constants.BASE_DOMAIN}"
          "*.www.${constants.BASE_DOMAIN}"
        ];
      };
    };
  };

  # NGINX is configured to use pre-existing certicates acquired by the ACME client
  services.nginx = {
    enable = true;

    virtualHosts = {
      # 404
      "_" = {
        useACMEHost = "${constants.BASE_DOMAIN}";
        forceSSL = true;
        locations."/" = {
          return = "404";
        };
      };

      # nginx-sso login endpoint (backed by the local Kanidm instance).
      "nginx-sso.${constants.BASE_DOMAIN}" = {
        useACMEHost = "${constants.BASE_DOMAIN}";
        forceSSL = true;
        locations."/" = {
          proxyPass = "http://127.0.0.1:8082";
          recommendedProxySettings = true;
          extraConfig = ''
            proxy_cookie_flags nginx-sso-main secure httponly samesite=lax;
          '';
        };
      };

      # Home page: the same SSO boundary as the apps, with a public /ip
      # diagnostic endpoint that reveals only the requester's own address.
      "${constants.BASE_DOMAIN}" = homeSso // {
        serverAliases = [ "www.${constants.BASE_DOMAIN}" ];
        locations = homeSso.locations // {
          "/" = {
            root = "${./home-page}";
            extraConfig = homeSso.locations."/".extraConfig;
          };
          "= /ip" = {
            return = "200 \"$remote_addr\\n\"";
            extraConfig = ''
              add_header Content-Type text/plain;
              add_header Cache-Control "no-store";
            '';
          };
        };
      };

      "hello.${constants.BASE_DOMAIN}" = {
        serverAliases = [ "hello.www.${constants.BASE_DOMAIN}" ];
        useACMEHost = "${constants.BASE_DOMAIN}";
        forceSSL = true;

        locations."/" = {
          return = "200 'Hello'";
          extraConfig = ''
            add_header Content-Type text/plain;
          '';
        };
      };
    };
  };
}
