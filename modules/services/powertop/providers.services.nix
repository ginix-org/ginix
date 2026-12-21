# services.powertop as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.powertop;
in
{
  config = lib.mkIfKernel config "services.powertop" [ "linux" ] {
    providers.services.units.powertop = {
      description = "powertop tunings";

      # tunes the devices present, so it waits for the device manager to settle
      requires =
        config.providers.services.lib.present [ "syslogd" ] ++ config.providers.devices.lib.upTo "settled";

      type.oneshot.command = "${lib.getExe cfg.package} --auto-tune";

      # powertop loads msr
      path = [ pkgs.kmod ];
    };
  };
}
