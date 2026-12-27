# Create a virtual host protected by Colin's local nginx-sso/Kanidm login.
let
  constants = import ../constants.nix;
  swJs = builtins.toFile "sw.js" ''
    self.addEventListener("install", function(e) { e.waitUntil(self.skipWaiting()); });
    self.addEventListener("activate", function(e) { e.waitUntil(self.clients.claim()); });
  '';
  mkSSOVirtualHost =
    {
      proxyPass,
      extraServerConfig ? "",
      extraLocationConfig ? "",
      extraAuthLocationConfig ? "",
      catch403 ? true,
      recommendedProxySettings ? true,
    }:
    {
      useACMEHost = constants.BASE_DOMAIN;
      forceSSL = true;

      extraConfig = ''
        error_page ${if catch403 then "401 403" else "401"} = @error401;

        client_max_body_size        100M;
        proxy_connect_timeout       300;
        proxy_send_timeout          300;
        proxy_read_timeout          300;
        send_timeout                300;
      ''
      + extraServerConfig;

      locations."/" = {
        inherit proxyPass recommendedProxySettings;
        proxyWebsockets = true;

        extraConfig = ''
          auth_request /sso-auth;

          auth_request_set $cookie $upstream_http_set_cookie;
          add_header Set-Cookie $cookie;
          proxy_cookie_flags nginx-sso-main secure httponly samesite=lax;

          auth_request_set $username $upstream_http_x_username;
          proxy_set_header X-WEBAUTH-USER $username;

          add_header Cache-Control "no-cache, no-store, must-revalidate";
          add_header Pragma "no-cache";
          add_header Expires "0";

          ${extraLocationConfig}
        '';
      };

      # Avoid an app service worker bypassing the auth locations on update.
      # Serve the file directly instead of using return: return bypasses the
      # server's allow/deny gates in gixy's security checks.
      locations."= /sw.js" = {
        alias = swJs;
        extraConfig = ''
          types { }
          default_type application/javascript;
          add_header Cache-Control no-cache;
        '';
      };

      locations."/sso-auth" = {
        proxyPass = "http://127.0.0.1:8082/auth";

        extraConfig = ''
          internal;
          proxy_pass_request_body off;
          proxy_set_header Content-Length "";
          proxy_set_header X-Origin-URI $request_uri;
          proxy_set_header X-Host $http_host;
          proxy_set_header X-Real-IP $remote_addr;
          proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto $scheme;

          ${extraAuthLocationConfig}
        '';
      };

      locations."@error401" = {
        extraConfig = ''
          # http.nix maps static-asset requests to the site root without an
          # if-in-location, which gixy correctly rejects.
          set $redirect_uri $sso_redirect_uri;
          return 302 https://nginx-sso.${constants.BASE_DOMAIN}/login?go=$redirect_uri;
        '';
      };
    };
in
mkSSOVirtualHost
