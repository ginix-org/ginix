# services.keventd as the providers.devices backend
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.keventd;

  # keventd ships in finit
  finit = pkgs.finit.override { udevSupport = true; };
in
{
  options.providers.devices.backend = lib.mkOption {
    type = lib.types.enum [ "keventd" ];
  };

  config = lib.mkIfKernel config "services.keventd" [ "linux" ] {
    providers.devices = {
      backend = "keventd";
      readsUdevRules = true;
      libudev = pkgs.libudev-zero;

      daemon = "keventd";

      # keventd -c coldplugs on start
      coldplug = null;
      settle = "${finit}/libexec/finit/keventd -S -t 30";

      initrdSettled = [ "keventd" ];
    };
  };
}
