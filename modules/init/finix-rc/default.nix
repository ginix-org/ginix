# A providers.services implementation backed by finix-rc (pkgs/finix-rc). It is not PID 1: it
# runs under a minimal init chosen with providers.init.backend, such as sinit or nxinit.
#
# No notify or pidfile readiness, no start/stop timeouts.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;

  thin = import ../../providers/services/thin.nix { inherit pkgs lib; };
in
{
  options.finix-rc.enable = lib.mkOption {
    type = lib.types.bool;
    default = false;
    example = true;
    description = ''
      Whether to supervise services with finix-rc. Sets {option}`providers.services.backend` to
      `finix-rc` by default. It needs a PID 1 to run under; see {option}`providers.init.backend`.
    '';
  };

  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "finix-rc" ];
    };
  };

  config = lib.mkMerge [
    (lib.mkIfKernel config "finix-rc" [ "linux" ] {
      providers.services.backend = lib.mkDefault "finix-rc";
    })

    (lib.mkIf (cfg.backend == "finix-rc") {
      providers.services.supportedFeatures = thin.supportedFeatures;

      providers.services.pid1.hosted = thin.hostedFor cfg;

      # unit states for initctl
      providers.services.ctl.status = thin.statusFor cfg;

      providers.services.switch = thin.switchFor cfg;
    })
  ];
}
