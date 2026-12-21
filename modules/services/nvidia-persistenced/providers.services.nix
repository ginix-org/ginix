# services.nvidia-persistenced as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.nvidia-persistenced;
  runtimeDir = "/var/run/nvidia-persistenced";

in
{
  config = lib.mkIfKernel config "services.nvidia-persistenced" [ "linux" ] {
    providers.services.units.nvidia-persistenced = {
      inherit (cfg) user group;

      description = "NVIDIA persistence daemon";
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      type.service = {
        command = "${lib.getExe cfg.package} " + lib.escapeShellArgs cfg.extraArgs;

        # no `fork` fallback: runsv and s6-supervise would restart the forking daemon forever, so
        # backends that cannot watch a pidfile are refused
        readiness.waitFor.pidfile.file = "${runtimeDir}/nvidia-persistenced.pid";
      };
    };

    providers.services.units.nvidia-persistenced-cleanup = {
      description = "clear the NVIDIA persistence daemon's runtime directory";
      type.shutdown.command = pkgs.writeShellScript "nvidia-persistenced-cleanup" ''
        ${lib.getExe pkgs.findutils} ${runtimeDir} -mindepth 1 -delete
      '';
    };

    providers.services.tmpfiles.rules = [
      {
        path = runtimeDir;
        type.directory = {
          mode = "0750";
          inherit (cfg) user group;
        };
      }
    ];
  };
}
