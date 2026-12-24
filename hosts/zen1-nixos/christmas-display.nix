{ pkgs, ... }:

let
  # Keep the scene self-contained: no remote assets or network access are
  # needed when the TV comes up. Nix puts the HTML in the store so the
  # declarative configuration does not depend on files in /home.
  scene = pkgs.runCommand "christmas-display-scene" { } ''
    mkdir -p $out
    cp ${./christmas-display/index.html} $out/index.html
  '';
in
{
  systemd.user.services.christmas-display = {
    description = "Christmas TV display — rotating 3D tree and snow";
    wantedBy = [ "graphical-session.target" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = "${pkgs.google-chrome}/bin/google-chrome --kiosk --no-first-run --no-default-browser-check --disable-session-crashed-bubble --disable-infobars --ozone-platform=wayland --user-data-dir=/home/cjdell/.local/share/christmas-display/chrome-profile file://${scene}/index.html";
      Restart = "on-failure";
      RestartSec = "5";
    };
  };
}
