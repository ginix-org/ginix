# services.thermald as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.thermald;
in
{
  config = lib.mkIfKernel config "services.thermald" [ "linux" ] {
    providers.services.units.thermald = {
      description = "thermal daemon service";

      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      type.service.command = "${lib.getExe cfg.package} " + lib.escapeShellArgs cfg.extraArgs;
    };
  };
}
