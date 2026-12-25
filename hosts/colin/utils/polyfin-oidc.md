# Polyfin native Kanidm OIDC on Colin

This is a first-run runbook, not a claim that Polyfin is already initialized.
The Nix module in `hosts/colin/services/polyfin.nix` now proxies Polyfin
directly behind the existing trusted-range gate; it no longer uses nginx-sso.
The Kanidm `polyfin` client is declared in `hosts/colin/services/kanidm.nix`
with the callback below and the existing sops `polyfin_oidc_client_secret`.

## Settings applied by the helper

`polyfin-oidc-configure.service` is a manually started oneshot. It is not
`wantedBy` a target and is not run by activation. After the first administrator
exists, it uses the Polyfin admin API to set or verify:

| Setting | Value |
| --- | --- |
| Public address | `https://polyfin.electronerds.com` |
| Issuer | `https://kanidm.electronerds.com/oauth2/openid/polyfin` |
| Client ID | `polyfin` |
| Client secret | read only from the sops runtime file; never written to Nix config, the store, or logs |
| Callback | `https://polyfin.electronerds.com/admin/api/provider/callback` (read-only in Polyfin, verified after saving) |
| User claim | `preferred_username` |
| Create accounts | `false` |
| Administrator claim/value | `groups` / `admins@kanidm.electronerds.com` |
| Other server name | `polyfin.electronerds.com` |
| Known proxies | preserve existing entries and add `127.0.0.1` and `10.88.0.1` |

Colin's Kanidm client is scoped to the existing `admins` group. The reference
host's `providerCreateAccounts=true` also relies on a separate `polyfin_users`
group, which Colin does not have. Do not enable universal account creation as
a substitute for that authorization boundary. The helper therefore leaves it
false. It also does **not** change a user's `providerOnly` flag: provider-only
mode must follow a successful link, not precede it.

## 1. Create the first administrator interactively

1. After the operator activates the configuration, create an SSH tunnel from
   the operator's machine to Colin's loopback published port and open
   `http://127.0.0.1:18088/admin/`:

   ```sh
   ssh -N -L 18088:127.0.0.1:18088 colin
   ```

   Use the loopback URL for first-run setup. The public HTTPS name is not yet a
   valid Polyfin Host/Origin pair until `publicAddress` and `serverNames` have
   been configured; do not rewrite setup requests to hide that mismatch.
2. Read the one-time setup code from `sudo podman logs polyfin` on Colin and
   use it in Polyfin's setup page. Create one administrator with a strong
   password. Do not create a second Polyfin account and do not assume that an
   account named `admin` already exists.
3. Keep the browser session signed in. If two-step sign-in is required, finish
   it interactively; the helper refuses to bypass it.

If setup is still required, stop here. The helper deliberately refuses to
create an administrator or to invent provider state.

## 2. Apply the native provider settings

Create a root-only credential file without putting the password in a shell
command, Nix file, or log:

```sh
sudo install -m 0600 /dev/null /root/polyfin-admin-credentials.json
sudoedit /root/polyfin-admin-credentials.json
```

The file must contain a JSON object with the first administrator's actual
`name` and `password` (for example, `{"name":"...","password":"..."}`).
Then start the oneshot manually:

```sh
sudo systemctl start polyfin-oidc-configure.service
```

The helper reads the OIDC client secret from the sops file at runtime. It does
not print the secret, settings response bodies, or credential contents. It
refuses if first-run setup is incomplete, password sign-in fails, two-step
sign-in is pending, or an existing provider setting differs without review.
After a successful run, remove the temporary administrator credential file:

```sh
sudo rm -f /root/polyfin-admin-credentials.json
```

The helper preserves Polyfin's existing `serverName`, `quickConnectEnabled`,
`legacyAuthorization`, and `language` values when it saves the provider
settings. If the Kanidm client secret is rotated, start this oneshot again so
Polyfin receives the new value; activation does not implicitly reapply it.

## 3. Link and only then enforce provider-only mode

1. Reload the admin app and sign in with the first administrator's password if
   the existing browser session is no longer valid.
2. Under **My account → Identity provider**, choose **Link with Kanidm** and
   complete the Kanidm login. Link the account to the existing built-in Kanidm
   `admin` service account, whose subject is
   `00000000-0000-0000-0000-000000000000`; do not add
   `provision.persons.admin` or create a replacement person.
3. Confirm that the callback returns to Polyfin and that the account is linked.
4. Only after that link, use the **Users** page to enable **Identity provider
   only** for the first administrator. This is the point at which password
   sign-in becomes refused. Do not claim this flag was set before linking.
5. Test a fresh Kanidm login, not an existing Polyfin cookie. Verify the native
   admin and web-player flows, the `preferred_username` and standard `groups`
   claims, and that a password attempt is refused after provider-only mode.

If the built-in Kanidm service account cannot complete the interactive link,
stop and report that requirement rather than creating a new Kanidm person or
enabling automatic account creation.

## Routing and network invariants

- Every public route preserves the same `Host`/`Origin` pair. First-run setup
  and restore use the SSH-tunneled loopback URL described above; the public
  name becomes usable after the helper saves `publicAddress` and `serverNames`.
  No route rewrites `Origin` or disables Polyfin's same-origin check.
- The server-level `allow` ranges and final `deny all` remain unchanged. Native
  Jellyfin API routes are proxied directly; they are not redirected to a
  browser OIDC flow.
- Polyfin still joins Stremio's network namespace with
  `--network=container:stremio`. Stremio publishes Polyfin's loopback port and
  owns the single `wg1` tunnel. Do not add a Polyfin WireGuard configuration or
  another tunnel.
