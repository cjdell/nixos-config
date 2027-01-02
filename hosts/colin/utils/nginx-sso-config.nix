{ config, lib, ... }:

let
  constants = import ../constants.nix;
in
lib.generators.toYAML { } {
  login = {
    title = "Sign in to ElectroNerds";
    default_method = "oidc";
    hide_mfa_field = true;
    names.oidc = "ElectroNerds";
  };

  cookie = {
    domain = ".${constants.BASE_DOMAIN}";
    authentication_key = "${config.sops.placeholder.nginx_sso_cookie_key}";
    expire = 86400;
  };

  # nginx-sso is only an internal auth service. Do not expose it directly.
  listen = {
    addr = "127.0.0.1";
    port = 8082;
  };

  audit_log = {
    targets = [ "fd://stdout" ];
    events = [
      "access_denied"
      "login_success"
      "login_failure"
      "logout"
      "validate"
    ];
    headers = [ "x-origin-uri" ];
    trusted_ip_headers = [
      "X-Forwarded-For"
      "RemoteAddr"
      "X-Real-IP"
    ];
  };

  acl.rule_sets = [
    {
      rules = [
        {
          field = "x-host";
          regexp = ".*";
        }
      ];
      # Every authenticated Kanidm identity may use the shared app edge.
      # Kanidm's per-client scope maps and each app's own roles remain separate.
      allow = [ "@_authenticated" ];
    }
  ];

  providers.oidc = {
    client_id = "nginx-sso";
    client_secret = "${config.sops.placeholder.nginx_sso_client_secret}";
    redirect_url = "https://nginx-sso.${constants.BASE_DOMAIN}/login";
    issuer_name = "ElectroNerds";
    issuer_url = "https://kanidm.${constants.BASE_DOMAIN}/oauth2/openid/nginx-sso";
    # The built-in admin service account has no mail attribute. Its `sub`
    # claim is always present and is the stable identity for the SSO cookie.
    user_id_method = "subject";
  };
}
