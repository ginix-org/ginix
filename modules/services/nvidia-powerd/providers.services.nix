# services.nvidia-powerd as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.nvidia-powerd;
in
{
  config = lib.mkIfKernel config "services.nvidia-powerd" [ "linux" ] {
    providers.services.units.nvidia-powerd = {
      description = "NVIDIA Dynamic Boost";
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      path = [ pkgs.util-linux ]; # nvidia-powerd wants lscpu

      type.service.command = "${cfg.package.bin}/bin/nvidia-powerd";
    };
  };
}
