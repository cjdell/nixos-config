{ lib }:

let
  # NB: NEVER wrap values in quotes here. sops templates substitute the real
  # secret at RUNTIME into the already-rendered file, so any quoting decision
  # made at build time only sees the placeholder path (/run/secrets/... which
  # is non-alnum) and would wrap the secret in literal quotes. podman
  # --env-file (unlike systemd EnvironmentFile) does not strip surrounding
  # quotes, which previously leaked `"..."` into e.g. DB_PASSWORD and
  # IMMICH_OAUTH_CLIENT_SECRET. Raw KEY=value is safe for all values on this
  # host (alphanumeric secrets, URLs, paths - no spaces or newlines).
  convertToEnvFile =
    attrs:
    (builtins.concatStringsSep "\n" (
      lib.mapAttrsToList (name: value: "${name}=${toString value}") attrs
    ));
in
{
  inherit convertToEnvFile;
}
