# Immich native Kanidm OIDC runbook (colin)

## Status and scope

The existing admin was linked through Immich's authenticated OAuth-link API and
a fresh OIDC login was verified on 2026-12-27. The admin remains `isAdmin=true`
with `oauthId` set to the built-in Kanidm subject. The admin password was reset
for the authenticated link; the new password is stored only in the root-only
`/root/immich-admin-credentials.json`, and a pre-change database backup is at
`/root/immich-pre-oauth-link-20261227.dump`.

The stage is now `cutover`: OAuth auto-launch is enabled and password login is
disabled. The cutover was deployed and confirmed on colin on 2026-12-27, and a
fresh native OIDC login was verified with password login disabled. This runbook
does not add a Kanidm person, change the built-in admin, or add custom claim maps.

## Configuration stages

`hosts/colin/services/immich.nix` contains a complete
`services.immich.settings` runtime configuration. The NixOS module renders it
and sets `IMMICH_CONFIG_FILE`; this is not a partial environment overlay.

- `oauth.enabled = true`
- `oauth.autoRegister = false`
- client ID `immich`, issuer
  `https://kanidm.electronerds.com/oauth2/openid/immich`
- `client_secret_post`, ES256, and standard `groups` /
  `preferred_username` claims. `roleClaim` is `immich_role`: Kanidm's `groups`
  values are SPNs, not Immich's literal `admin`/`user` roles, so they must not be
  used for role mapping
- `clientSecret._secret` names only the existing sops file path. The NixOS
  module loads that file through a runtime credential. Do not replace this with
  a placeholder or a literal value.
- `server.externalDomain` is retained explicitly because the existing
  database-backed config has that non-default value.

The stage flag has these effects:

| Stage | OAuth | Password login | Photos nginx |
| --- | --- | --- | --- |
| `link` | enabled, auto-registration off | still enabled as fallback | direct proxy; no nginx-sso auth layer |
| `cutover` (current) | enabled, auto-registration off, auto-launch on | disabled | direct proxy; no nginx-sso auth layer |

Both stages use the direct photos proxy. There is no `auth_request`,
`/sso-auth`, or `@error401` nginx-sso location. The link endpoint still requires
Immich's authenticated-session guard; the link stage's password login is only a
temporary fallback until the fresh OIDC check succeeds.

## Read-only validation commands

Run these from `colin`; they do not print credentials or tokens.

### Immich feature flags

```sh
curl -fsS --max-time 10 https://photos.electronerds.com/api/server/features |
  grep -oE '"(oauth|oauthAutoLaunch|passwordLogin|configFile)":(true|false)'
```

Expected in `link`: `oauth=true`, `oauthAutoLaunch=false`,
`passwordLogin=true`, `configFile=true`.

Expected in `cutover`: `oauth=true`, `oauthAutoLaunch=true`,
`passwordLogin=false`, `configFile=true`.

### Kanidm PKCE metadata

```sh
curl -kfsS --max-time 10 \
  https://127.0.0.1:8999/oauth2/openid/immich/.well-known/openid-configuration |
  grep -oE '"code_challenge_methods_supported":\[[^]]*\]'
```

Expected: `["S256"]`. An empty list, a discovery error, or a missing Immich
client means **stop**: do not disable password login or proceed to cutover.

To verify that Immich actually emits PKCE without printing the authorization URL
or cookie values, run this after the link-stage deployment:

```sh
tmp="$(mktemp -d /tmp/opencode/immich-pkce.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
curl -fsS --max-time 10 -c "$tmp/cookies" \
  -H 'Content-Type: application/json' \
  --data '{"redirectUri":"https://photos.electronerds.com/auth/login"}' \
  https://photos.electronerds.com/api/oauth/authorize >"$tmp/response"
grep -q 'code_challenge=' "$tmp/response" &&
  grep -q 'code_challenge_method=S256' "$tmp/response" &&
  echo 'PKCE authorization request verified'
```

The temporary cookie/response files are removed by the trap. A missing challenge
or an error means **stop**; do not disable password login.

### Existing Immich user and link

```sh
PSQL_PKG="$(nix eval --raw .#nixosConfigurations.colin.config.services.postgresql.package)"
sudo -n -u postgres "$PSQL_PKG/bin/psql" -d immich -Atc \
  "SELECT email, \"isAdmin\", COALESCE(\"oauthId\", '<null>') FROM \"user\" ORDER BY email;"
```

Expected after a successful link: exactly one row for
`admin@electronerds.com`, `isAdmin=t`, and `oauthId` equal to the built-in Kanidm
subject `00000000-0000-0000-0000-000000000000`. Do not select password hashes,
sessions, tokens, or the system-config value.

## Stage 1: link the existing admin

1. Deploy the `link` stage only with separate operator approval. On colin, any
   eventual activation must be followed by `sudo nixos-confirm` within the
   auto-rollback window. This session did not do that.
2. Confirm the feature flags and PKCE metadata above.
3. Sign in to the existing Immich admin with its current password while the
   `link` stage's password fallback is active. The photos vhost now proxies
   directly and does not use nginx-sso. Open Immich **User Settings** and use
   **Link OAuth account** (the authenticated `POST /api/oauth/link` flow).
   Complete the Kanidm login as the built-in admin. Do not create a new Immich
   user and do not update `user.oauthId` directly in SQL.
4. Run the read-only user query above and confirm the existing admin and the
   built-in subject are linked.
5. Log out, then perform a **new** native OIDC login. Do not treat an existing
   password session as proof. Confirm that the same `admin@electronerds.com`
   admin is usable and that no additional user exists.

If either the link or the fresh login cannot be completed, remain in `link` and
report the failed step; do not proceed to stage 2.

## Stage 2: cutover, only after both checks pass

After the existing admin is linked **and** a fresh OIDC login has succeeded,
change exactly this line in `hosts/colin/services/immich.nix`:

```nix
oidcStage = "link";
```

to:

```nix
oidcStage = "cutover";
```

That single change disables `passwordLogin` and enables OAuth auto-launch.
nginx-sso was already removed from the photos vhost in the `link` stage; do not
reintroduce it. Deploy only with separate approval, then run
`sudo nixos-confirm` on colin within the auto-rollback window.

After cutover, repeat the feature, PKCE, and user queries. Also verify that the
rendered photos nginx configuration contains no nginx-sso auth locations and
that a fresh native OIDC login still works with password login disabled.

## Verification completed

- The authenticated link returned the existing `admin@electronerds.com` user with
  `oauthId=00000000-0000-0000-0000-000000000000`.
- A fresh native OIDC login returned HTTP 201 for the same admin with
  `isAdmin=true`; auto-registration remains disabled.
- The database contains exactly one user, and the linked admin remains
  `isAdmin=true`.
- After cutover, the live feature flags report `oauthAutoLaunch=true` and
  `passwordLogin=false`; a fresh native OIDC login returned HTTP 201 for the same
  admin with `isAdmin=true`.
