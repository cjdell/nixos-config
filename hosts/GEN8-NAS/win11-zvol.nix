{ ... }:

{
  services.nbd.server = {
    enable = true;
    listenAddress = "192.168.49.23";
    exports."win11-iot" = {
      path = "/dev/zvol/sas-24tb/win11-iot";
      allowAddresses = [ "192.168.49.55" ];
    };
    exports."win11-iot-precision" = {
      path = "/dev/zvol/sas-24tb/win11-iot-precision";
      allowAddresses = [
        "192.168.49.68"
        "192.168.49.191"
      ];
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

  services.sanoid.datasets."sas-24tb/win11-iot-precision" = {
    autosnap = true;
    autoprune = true;
    hourly = 24;
    daily = 7;
    weekly = 4;
    monthly = 0;
    yearly = 0;
  };
}
