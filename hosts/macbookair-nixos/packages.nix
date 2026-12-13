pkgs: with pkgs; [
  nushell
  tmux
  screen
  btop # interactive hardware dashboard (network, battery, temps)

  vim
  zed-editor
  wget
  git
  vscode
  nil
  nixfmt
  direnv
  just

  inetutils
  kdePackages.partitionmanager
  kdePackages.plasma-disks
  kdePackages.kalgebra
  linssid
  wireshark
  # qemu_full enables cephSupport, which drags in ceph + its whole Python
  # test environment (pikepdf, webtest, dask, pyarrow, ...) and builds from
  # source on aarch64. We don't use Ceph/RBD, so disable it.
  (qemu_full.override { cephSupport = false; })
  usbutils
  pciutils
  mesa-demos
  signal-desktop
  chromium

  distrobox
  distrobox-tui
  distroshelf

  # podman helpers (the fleet's common/podman.nix supplies podman itself).
  dive # look into docker image layers
  podman-tui # status of containers in the terminal

  # hw - one-shot hardware info (battery, AC, watts, temps, network speed)
  (writeShellScriptBin "hw" ''
    # Reads everything from sysfs, so it needs no root (works on Asahi Linux).
    printf '=== Power ===\n'

    # AC / USB-C supplies (Mains, USB, ...)
    for ps in /sys/class/power_supply/*; do
      [ -d "$ps" ] || continue
      type=$(cat "$ps/type" 2>/dev/null || true)
      case "$type" in
        Mains|USB|USB_C|USB_PD)
          online=$(cat "$ps/online" 2>/dev/null || echo 0)
          state=disconnected
          [ "$online" = "1" ] && state=connected
          printf '  %-14s %s\n' "$(basename "$ps"):" "$state"
          ;;
      esac
    done

    # Battery
    for ps in /sys/class/power_supply/*battery*; do
      [ -d "$ps" ] || continue
      status=$(cat "$ps/status" 2>/dev/null || true)
      cap=$(cat "$ps/capacity" 2>/dev/null || true)
      pw=$(cat "$ps/power_now" 2>/dev/null || true)
      en=$(cat "$ps/energy_now" 2>/dev/null || true)

      line="  $(basename "$ps"): ''${status:-unknown}"
      if [ -n "$cap" ]; then
        line="$line, ''${cap}%"
        if [ -n "$pw" ]; then
          # power_now is in microwatts; show charge/discharge as signed watts
          watts=$(awk -v u="$pw" -v s="$status" 'BEGIN {
            if (s == "Discharging") printf "%.2f", -u / 1e6; else printf "%.2f", u / 1e6 }')
          line="$line, ''${watts} W"
        fi
        if [ -n "$en" ]; then
          wh=$(awk -v u="$en" 'BEGIN { printf "%.1f", u / 1e6 }')
          line="$line, ''${wh} Wh"
        fi
      fi
      printf '%s\n' "$line"
    done

    printf '\n=== Temperatures ===\n'
    for h in /sys/class/hwmon/hwmon*; do
      [ -d "$h" ] || continue
      name=$(cat "$h/name" 2>/dev/null || basename "$h")
      for t in "$h"/temp*_input; do
        [ -f "$t" ] || continue
        id=$(basename "$t" | sed 's/temp\([0-9]*\)_input/\1/')
        label=$(cat "$h/temp''${id}_label" 2>/dev/null || true)
        raw=$(cat "$t" 2>/dev/null) || continue
        if [ "$raw" -ge 1000 ] 2>/dev/null; then
          c=$(awk -v m="$raw" 'BEGIN { printf "%.1f", m / 1000 }')
        else
          c="''${raw} (raw units)"
        fi
        if [ -n "$label" ]; then
          printf '  %-32s %s C\n' "''${name} (''${label}):" "$c"
        else
          printf '  %-32s %s C\n' "''${name} temp''${id}:" "$c"
        fi
      done
    done

    printf '\n=== Network ===\n'
    iface=$(ip -o route get 1.1.1.1 2>/dev/null | sed -n 's/.*dev \([^ ]*\).*/\1/p' | head -n 1)
    if [ -z "$iface" ]; then
      for i in /sys/class/net/*; do
        [ -d "$i" ] || continue
        [ "$(cat "$i/operstate" 2>/dev/null || true)" = "up" ] || continue
        case "$(basename "$i")" in
          lo | virbr0 | tailscale0) continue ;;
        esac
        iface=$(basename "$i")
        break
      done
    fi
    if [ -n "$iface" ]; then
      rx1=$(cat "/sys/class/net/$iface/statistics/rx_bytes" 2>/dev/null || echo 0)
      tx1=$(cat "/sys/class/net/$iface/statistics/tx_bytes" 2>/dev/null || echo 0)
      sleep 1
      rx2=$(cat "/sys/class/net/$iface/statistics/rx_bytes" 2>/dev/null || echo 0)
      tx2=$(cat "/sys/class/net/$iface/statistics/tx_bytes" 2>/dev/null || echo 0)
      rxr=$(awk -v a="$rx1" -v b="$rx2" 'BEGIN { d = b - a; if (d < 0) d = 0; printf "%.0f", d }')
      txr=$(awk -v a="$tx1" -v b="$tx2" 'BEGIN { d = b - a; if (d < 0) d = 0; printf "%.0f", d }')
      printf '  %-10s %s down / %s up\n' "$iface:" \
        "$(numfmt --to=iec --suffix=B/s "$rxr")" \
        "$(numfmt --to=iec --suffix=B/s "$txr")"
      if [ -f "/sys/class/net/$iface/speed" ]; then
        printf '  %-10s link %s Mb/s\n' "" "$(cat "/sys/class/net/$iface/speed")"
      fi
    else
      printf '  no active interface found\n'
    fi
  '')
]
