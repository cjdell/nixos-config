# Colin container networking

Podman DNS is disabled. Every repo-managed container on the `podman` network has an explicit `--ip`; automatic allocation is not used. Host-network containers and containers joining another container's namespace are the intentional exceptions.

## Address assignments

| Container | Address | Notes |
|---|---|---|
| thirtyfile | `10.88.0.15` | Active |
| frigate | `10.88.0.16` | Active |
| whoogle | `10.88.0.17` | Active |
| filebrowser | `10.88.0.18` | Retired module retained for recovery |
| adguard | `10.88.0.19` | Active |
| librespeed | `10.88.0.23` | Active |
| stremio | `10.88.0.79` | Retired module retained for recovery |
| seerr | `10.88.0.90` | Active |
| radarr | `10.88.0.91` | Active |
| sonarr | `10.88.0.92` | Active |
| prowlarr | `10.88.0.93` | Active |
| bittorrent | `10.88.0.94` | Active; owns the media `wg1` namespace |

Jellyfin, Home Assistant and UniFi use `--network=host`, so they have no Podman IP. Seerr reaches Jellyfin through the Podman gateway at `10.88.0.1:8096`; the nftables input rule permits that Podman source while dropping other non-loopback access to Jellyfin's HTTP listeners.

Polyfin and the retired qBittorrent/Stremio arrangement use shared network namespaces rather than separate Podman IPs. Do not add a second media VPN or move the tunnel to the host. qBittorrent currently owns the only media `wg1` tunnel; host `wg0` and Tailscale remain unchanged.

## Audit after a container change

```bash
sudo podman ps --format '{{.Names}}'
for name in $(sudo podman ps --format '{{.Names}}'); do
  sudo podman inspect "$name" --format '{{.Name}} {{.NetworkSettings.IPAddress}} {{json .NetworkSettings.Networks}}'
done
```

Every `podman`-network container should show the address in the table. If an address moved, fix the module's `extraOptions` with `--ip=...`, redeploy, and verify it again; do not edit clients to follow a moved container. For VPN work, inspect the container namespace rather than the host routing table, and verify the container's public IP as well as the WireGuard handshake.
