# udevd as a providers.services unit. Coldplug and settle are in providers.devices.nix.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.udev;
in
{
  config = lib.mkIfKernel config "services.udev" [ "linux" ] {
    providers.services.units.udevd = {
      description = "device event daemon (${cfg.package.pname})";

      type.service = {
        # fork readiness. The coldplug waits for the control socket.
        command = "${cfg.package}/bin/udevd" + lib.optionalString cfg.debug " -D";
        readiness = "fork";
      };
    };
  };
}
