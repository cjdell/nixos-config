# Polyfin native Kanidm OIDC on Colin

This is a first-run runbook. The Nix module in `hosts/colin/services/polyfin.nix` proxies Polyfin directly; it does not use nginx-sso. The Kanidm `polyfin` client is declared in `hosts/colin/services/kanidm.nix` with the callback below and the existing sops `polyfin_oidc_client_secret`. The public vhost has no network-range gate: Polyfin's own provider-only login is the authentication boundary, and its published port remains loopback-only.

## Settings applied by the helper

`polyfin-oidc-configure.service` is a manually started oneshot. It is not `wantedBy` a target and is not run by activation. After the first administrator exists, it uses the Polyfin admin API to set or verify:

| Setting | Value |
| --- | --- |
| Public address | `https://polyfin.electronerds.com` |
| Issuer | `https://kanidm.electronerds.com/oauth2/openid/polyfin` |
| Client ID | `polyfin` |
| Client secret | read only from the sops runtime file; never written to Nix config, the store, or logs |
| Callback | `https://polyfin.electronerds.com/admin/api/provider/callback` (read-only in Polyfin, verified after saving) |
| User claim | `preferred_username` |
| Create accounts | `true` for members of the dedicated `polyfin_users` group |
| Administrator claim/value | `groups` / `admins@kanidm.electronerds.com` |
| Other server name | `polyfin.electronerds.com` |
| Known proxies | preserve existing entries and add `127.0.0.1` and `10.88.0.1` |

Colin's Kanidm client includes the standard person scopes, and `polyfin_users` controls which identities may create Polyfin accounts. Its membership includes the built-in `admin` service account and Jack. The separate `admins` group remains the administrator-role claim and is not an authorization scope for this client. The helper does **not** change a user's `providerOnly` flag: provider-only mode must follow a successful link, not precede it.

## 1. Bootstrap the first administrator over loopback

Perform this before removing the old public network gate. Use only `http://127.0.0.1:18088/admin/` (or an SSH tunnel to that address); do not open first-run setup through the public HTTPS name. Read the one-time setup code from `sudo podman logs polyfin` on Colin and create one administrator with a strong password. Do not create a second Polyfin account. Keep the browser session signed in; if two-step sign-in is required, finish it interactively. The settings helper refuses to bypass a pending two-step sign-in.

The one-time bootstrap can instead use the loopback admin API directly, with the setup code and a random temporary password held only in a root-only file. It must finish the Kanidm link, enable provider-only mode, verify a fresh provider login, and remove that file before the public vhost is made open.

## 2. Apply the native provider settings

Create a root-only credential file without putting the password in a shell command, Nix file, or log:

```sh
sudo install -m 0600 /dev/null /root/polyfin-admin-credentials.json
sudoedit /root/polyfin-admin-credentials.json
```

The file must contain a JSON object with the first administrator's actual `name` and `password` (for example, `{"name":"...","password":"..."}`). Then start the oneshot manually:

```sh
sudo systemctl start polyfin-oidc-configure.service
```

The helper reads the OIDC client secret from the sops file at runtime. It does not print the secret, settings response bodies, or credential contents. It refuses if first-run setup is incomplete, password sign-in fails, two-step sign-in is pending, or an existing provider setting differs without review. After a successful run, remove the temporary administrator credential file:

```sh
sudo rm -f /root/polyfin-admin-credentials.json
```

The helper preserves Polyfin's existing `serverName`, `quickConnectEnabled`, `legacyAuthorization`, and `language` values when it saves the provider settings. If the Kanidm client secret is rotated, start this oneshot again so Polyfin receives the new value; activation does not implicitly reapply it.

## 3. Link and only then enforce provider-only mode

Link the first administrator to the existing built-in Kanidm `admin` service account, whose subject is `00000000-0000-0000-0000-000000000000`; do not add `provision.persons.admin` or create a replacement person. The browser flow is **My account → Identity provider → Link with Kanidm**, or the equivalent loopback admin API flow during bootstrap. Confirm that the callback returns to Polyfin and that the account is linked.

Only after that link, enable **Identity provider only** for the first administrator. This is the point at which password sign-in becomes refused; do not claim this flag was set before linking. Test a fresh Kanidm login, not an existing Polyfin cookie. Verify the native admin and web-player flows, the `preferred_username` and standard `groups` claims, and that a password attempt is refused after provider-only mode. With `polyfin_users` limited to its declared members, a fresh provider login reuses an existing linked account or creates a regular account for a member such as Jack; automatic creation is for a deliberately expanded group, not a second manual Polyfin provisioning step.

## Routing and network invariants

- Every public route preserves the same `Host`/`Origin` pair. First-run setup and restore use the SSH-tunneled loopback URL described above; the public name becomes usable after the helper saves `publicAddress` and `serverNames`. No route rewrites `Origin` or disables Polyfin's same-origin check.

- The old public `allow` ranges and final `deny all` are removed only after the loopback bootstrap and provider-only verification. Native Jellyfin API routes are proxied directly; they are not redirected to a browser OIDC flow.

- Polyfin still joins Stremio's network namespace with `--network=container:stremio`. Stremio publishes Polyfin's loopback port and owns the single `wg1` tunnel. Do not add a Polyfin WireGuard configuration or another tunnel.
