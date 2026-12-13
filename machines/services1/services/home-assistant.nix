# MODULE — Home Assistant, moved off `apps1` (10.3.1.30) onto this box on 2026-11-16.
#
# The move itself, the client map it had to satisfy, and the legacy `10.3.1.30:8123`
# proxy that is watching for whoever still dials the old address:
# `docs/home-assistant-on-services1-2026-11-16.md`.  What is here is the four things
# the flake has to get right; the rest is runtime state under `/srv/homeassistant`,
# which the flake only mounts and never edits.
#
# WHY THE HOST NETWORK — and why this is the only container on this box that takes it
#
# The old unit on `apps1` was `docker run --network=host --privileged`, and host
# networking is not incidental there: HA's `matter`, `thread`, `apple_tv` and `zeroconf`
# half depend on sending and receiving **multicast on the LAN**, which a podman NAT
# network does not carry, and clients that dial HA by address rather than by name must
# reach it on `:8123` with their real source IP intact.  Publishing `8123:8123` on a
# bridge instead would have preserved the browser path and quietly broken discovery,
# and would have made every direct client arrive as the podman gateway (`10.88.0.1`),
# which is in nobody's `trusted_proxies`.
#
# The cost is stated plainly so it is not a surprise later: HA now answers `:8123` on
# **every address this box has**, unauthenticated as far as the network is concerned
# (HA's own auth is the boundary — there is no `sso = true` row for it in
# `common/front-door.nix`, and the authentik round-trip is an HA login flow, not a gate).
# That is exactly the surface `apps1` had, and `machines/services1/networking.nix` runs
# with `networking.firewall.enable = false`, so nothing here is newly exposed by the
# move; it is newly exposed *by this box*, which is a different audience of one.
#
# WHY NO `--privileged`, and why nothing is passed on `/dev` — this is the landmine
#
# `apps1` had no serial device at all, so the `zha` entry in HA's
# `.storage/core.config_entries` (a "Sonoff Zigbee 3.0 USB Dongle Plus" on
# `/dev/ttyUSB0`) has never once had a radio there; it is inert config.  This box's
# `/dev/ttyUSB0` **is** a radio — the `SMLIGHT SLZB-06M` that
# `machines/services1/services/zigbee2mqtt.nix` already owns (`port: /dev/ttyUSB0`,
# `adapter: ember`).  Reproducing `--privileged` here would hand that same dongle to the
# copied ZHA entry, and two Zigbee stacks on one coordinator is not a benign race: every
# Zigbee entity in HA arrives through zigbee2mqtt over MQTT, so winning the serial port
# is how HA "moves" and the whole mesh goes dark.
#
# So no device is passed, which is what reproduces the *measured* behaviour on the old
# box (a ZHA entry with no radio) rather than its declared behaviour.  If ZHA is ever
# genuinely wanted here, the decision is "which of the two stacks owns the dongle", not
# one flag; if some other integration turns out to need a device, name the device.
#
# WHY THE TAG IS A VERSION AND NOT `:stable`
#
# The old unit pulled `:stable` in `ExecStartPre` on every start, which is how HA core
# went `2026.10.0` → `2026.10.4` on `apps1` without anyone touching anything, and 2026.10.4
# turned the Frigate integration's deprecated `via_device` into a fatal error — twelve
# failed camera-entity registrations, cameras grey while their sensors kept counting
# (`docs/homeassistant-frigate-via-device-2026-11-02.md`).  It has drifted twice since:
# `.HA_VERSION` read `2026.10.4` on 2026-11-02 and `2026.11.0` on 2026-11-16.
#
# `2026.11.0` is therefore **the version the box was already running**, so the move
# carries no core change, and the pin closes the open item in `docs/follow-ups.md`
# ("Home Assistant on `apps1` runs whatever `:stable` meant today").  Existence of the
# tag was checked before this line was written, not assumed: the manifest for
# `ghcr.io/home-assistant/home-assistant:2026.11.0` answers 200.  A pin that cannot be
# pulled takes HA down at the next start, so bump it deliberately —
# `docker pull` it first, or read `just ha-status`.
#
# It also means HA stops updating by itself, which is the point.  The nightly
# `update-containers.timer` (`machines/services1/containers.nix`) walks *running*
# containers, re-pulls each image, and restarts the unit when the digest moved; against
# a pinned tag the digest never moves, so that timer leaves Home Assistant alone.
# Upgrading HA is now an edit to `HA_IMAGE` below plus a switch.
# WHY THE CUSTOM COMPONENTS' DEPENDENCIES ARE IN THE FLAKE
#
# HA installs a custom integration's `requirements` at boot with pip. On the 2026-12-12 14:11 restart
# that install failed — `Attempting install of hass-web-proxy-lib==0.0.8` / `Unable to install package
# hass-web-proxy-lib==0.0.8` / `Failed to fetch: https://wheels.home-assistant.io/musllinux-index/hass-web-proxy-lib/`
# and `Failed to fetch: https://pypi.org/simple/hass-web-proxy-lib/` — and with it the integration
# never loaded, so its proxy views (`/api/frigate/notifications/<id>/thumbnail.jpg`, `/snapshot.jpg`)
# 404'd and the camera feed in `#cameras` stopped having pictures. `additional_ca` failed the same
# boot for `aiofiles==24.1.0`. Both are the same class of fault: **a component's ability to work
# depends on a network fetch at the moment it starts**, and a box that boots without reaching PyPI
# boots without its integrations.
#
# So the two pinned wheels the integrations ask for are fetched here, at build time, and mounted
# read-only into the container with `PYTHONPATH` pointing at them. `is_installed()` in
# `homeassistant/util/package.py` is `importlib.metadata.version(name)`, and `sys.path` is searched
# in order, so an entry ahead of site-packages *satisfies* the requirement without pip ever being
# called: measured in the container with the store path mounted at `/ha-deps`,
# `importlib.metadata.version('hass-web-proxy-lib')` → `0.0.8` and
# `importlib.metadata.version('aiofiles')` → `24.1.0`, while site-packages still holds aiofiles 25.1.0.
#
# The versions are the ones the manifests pin — `custom_components/frigate/manifest.json` requires
# `hass-web-proxy-lib==0.0.8` and `titlecase==2.4.1` (the latter is already in the image), and
# `custom_components/additional_ca/manifest.json` requires `aiofiles==24.1.0` — so pinning them is
# what HA would have installed anyway; the difference is *when* and *from where*. Hashes are the
# sha256 PyPI reports for those exact files, and `hass-web-proxy-lib`'s metadata says
# `requires_python: <4.0,>=3.14.2`, which the image's Python 3.14.10 satisfies.
#
# Re-verify after any change here:
#
#   sudo podman exec home-assistant python -c "import importlib.metadata as m; print(m.version('hass-web-proxy-lib'), m.version('aiofiles'))"
#
# must print `0.0.8 24.1.0`. Bumping an integration's version means bumping the wheel here in the
# same commit, or the integration goes back to boot-time pip.
{
  config,
  lib,
  pkgs,
  ...
}: let
  HA_IMAGE = "ghcr.io/home-assistant/home-assistant:2026.11.0";
  HA_STATE = "/srv/homeassistant";

  # The pinned wheels, unzipped into one store path. A wheel is a zip, so `unzip` is the whole
  # install; there is nothing to compile.
  haPinnedDeps = pkgs.runCommand "home-assistant-pinned-deps" {nativeBuildInputs = [pkgs.unzip];} ''
    mkdir -p $out
    ${lib.concatMapStringsSep "\n" (w: ''unzip -q ${w.whl} -d $out'') [
      {
        name = "hass-web-proxy-lib-0.0.8";
        whl = pkgs.fetchurl {
          url = "https://files.pythonhosted.org/packages/0a/5a/36106fa0e8cecbfe93537824c8c8b93c87cf3ccf1eb12aaed87a4c60c0e8/hass_web_proxy_lib-0.0.8-py3-none-any.whl";
          sha256 = "2e26d944f80a0f1459eb4c8ff15e0e5d84daa5775b71fa9885769427d2392706";
        };
      }
      {
        name = "aiofiles-24.1.0";
        whl = pkgs.fetchurl {
          url = "https://files.pythonhosted.org/packages/a5/45/30bb92d442636f570cb5651bc661f52b610e2eec3f891a5dc3a4c3667db0/aiofiles-24.1.0-py3-none-any.whl";
          sha256 = "b4ec55f4195e3eb5d7abd1bf7e061763e864dd4954231fb8539a0ef8bb8260e5";
        };
      }
    ]}
  '';
in {
  virtualisation.oci-containers.containers.home-assistant = {
    image = HA_IMAGE;
    autoStart = true;
    volumes = [
      "${HA_STATE}:/config"
      # Read-only: the container never writes into its dependencies, and a store path is read-only
      # by construction. HA's `/config` volume is the state; this one is the code.
      "${haPinnedDeps}:/ha-deps:ro"
    ];
    environment = {
      TZ = "Europe/London";
      # See the header: this is what stops the integrations from pip-installing at boot.
      PYTHONPATH = "/ha-deps";
    };
    # `networkMode` does not exist in this pinned nixpkgs' oci-containers — measured:
    # `error: The option `virtualisation.oci-containers.containers.home-assistant.networkMode'
    # does not exist`, suggesting `networks`.  `networks = [ "host" ]` would put the
    # module's own network abstraction in the path instead of the flag, so the flag is
    # the honest form.  `hostname` is likewise dropped: with the host network it is
    # ignored, and config that cannot take effect is the kind this repo deletes.
    # Read the rendered unit back after any change here: podman must be offered
    # `--network=host` exactly once and no `-p` at all.
    extraOptions = [
      "--network=host"
      # The two capabilities two of HA's components ask for by name, and nothing wider.
      # Without them the container logs two ERRORs on every start — `habluetooth.manager:
      # Missing required permissions for Bluetooth management … Add NET_ADMIN and NET_RAW`
      # and `aiodhcpwatcher: Cannot watch for dhcp packets: [Errno 1] Operation not
      # permitted` — both of them consequences of dropping `--privileged`, both of them
      # something the next reader will file as an incident.  Neither is a working feature
      # on either box: `apps1` has **no Bluetooth adapter at all** (`/sys/class/bluetooth/`
      # empty, no Bluetooth device in `lsusb`), so its privileged habluetooth had nothing
      # to recover, and the DHCP watcher only *discovers new* ESPHome devices, all three
      # of which are configured by static host.  Granting the two caps anyway is the
      # deliberate choice: it buys back what the old box could do, and — unlike
      # `--privileged` — it does **not** open `/dev`, so the SLZB-06M above stays
      # zigbee2mqtt's.  Re-verify with:
      # `sudo podman logs home-assistant 2>&1 | grep -ciE "habluetooth|dhcp packets"` → 0.
      "--cap-add=NET_ADMIN"
      "--cap-add=NET_RAW"
    ];
  };

  # Host networking and `ports` are mutually exclusive in podman, and oci-containers
  # still emits `-p` for anything listed there; assert rather than discover it in a
  # container that fails to start at 3am.
  assertions = [
    {
      assertion = config.virtualisation.oci-containers.containers.home-assistant.ports == [];
      message = "home-assistant runs on the host network: `ports` would emit `-p` and podman would refuse.";
    }
  ];

  # The state directory must exist before the container starts, or podman creates it as
  # an empty root-owned dir and HA boots into an empty house with no way back that is not
  # a restore.  Deliberately *not* a recursive `chown`: the old box ran HA as root inside
  # the container against a root-owned tree, this one does the same, and the tree is
  # 556 MB — `docs/home-assistant-on-services1-2026-11-16.md` has the sizes and why the
  # copy skips the 278 MB of 2024 `*.corrupt.*` debris that came with it.
  system.activationScripts.home-assistant-dir = lib.stringAfter ["users"] ''
    mkdir -p ${HA_STATE}
  '';
}
