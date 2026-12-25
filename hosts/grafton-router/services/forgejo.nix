{
  # Forgejo itself performs Kanidm OIDC login; this is a plain proxy vhost, not
  # the router-wide nginx-sso auth_request flow used by some other services.
  services.nginx.virtualHosts."git.home.chrisdell.info" = {
    useACMEHost = "chrisdell.info";
    forceSSL = true;

    locations."/" = {
      proxyPass = "http://192.168.49.23:3000";
      recommendedProxySettings = true;
      proxyWebsockets = true;

      extraConfig = ''
        client_max_body_size 512M;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
      '';
    };
  };
}
