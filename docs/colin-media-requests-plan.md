# Colin media requests migration

Target: replace Colin's Stremio/Polyfin stack with Jellyfin + Seerr, Radarr, Sonarr, Prowlarr and qBittorrent. Retain Colin's single-admin identity model and use public indexers initially. Retire both Stremio and Polyfin; retain their old modules and data for recovery.

## Progress

- [x] Backup affected state and record the current baseline.
- [x] Add the media request/download modules, stable networking and sops secrets.
- [x] Automate Kanidm, Jellyfin, Seerr, *Arr and qBittorrent account glue.
- [x] Retire Stremio/Polyfin and transfer the single VPN namespace to qBittorrent.
- [x] Build and test the Colin configuration.
- [x] Deploy, confirm the generation and verify the request reaches qBittorrent.

## Implementation notes

- Use `/electronerds/ds-private/Downloads` and `/electronerds/ds-private/Videos` for persistent downloads and the Jellyfin library.
- Keep qBittorrent's existing configuration and downloads. Put new application configuration under `/electronerds/ds-private`.
- qBittorrent owns the only media `wg1` tunnel. Host `wg0` and Tailscale stay unchanged.
- Use the existing Kanidm/Jellyfin SSO setup. Seerr, Radarr, Sonarr, Prowlarr and qBittorrent use nginx-sso; do not enable their local password logins.
- The provisioner must be idempotent and must not require browser first-run setup or manually created backend accounts.
- Colin has auto-rollback with a five-minute timeout. Arm the remote rebuild guard, verify reachability, then run `sudo nixos-confirm` after activation.
