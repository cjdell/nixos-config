{ ... }:

{
  services.nbd.server = {
    enable = true;
    listenAddress = "192.168.49.23";
    exports."win11-iot" = {
      path = "/dev/zvol/sas-24tb/win11-iot";
      allowAddresses = [ "192.168.49.55" ];
    };
  };

  services.sanoid.datasets."sas-24tb/win11-iot" = {
    autosnap = true;
    autoprune = true;
    hourly = 24;
    daily = 7;
    weekly = 4;
    monthly = 0;
    yearly = 0;
  };
}
