# r53-ddns.nix
{ pkgs, route53Creds }:

# Define the function that takes hostname, domain, and zone as arguments.
{
  hostname,
  domain,
  zone,
  serviceName ? null,
}:
let
  unitName = if serviceName == null then "r53-ddns-${zone}" else serviceName;
in
{
  systemd.timers."${unitName}" = {
    description = "${unitName} timer";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "15min";
    };
  };

  systemd.services."${unitName}" = {
    description = "${unitName} service";
    serviceConfig = {
      ExecStart = "${pkgs.r53-ddns}/bin/r53-ddns -zone-id ${zone} -domain ${domain} -hostname ${hostname}";
      EnvironmentFile = route53Creds;
      DynamicUser = true;
    };
  };
}
