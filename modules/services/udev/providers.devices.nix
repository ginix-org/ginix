# services.udev as the providers.devices backend
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.udev;
in
{
  options.providers.devices.backend = lib.mkOption {
    type = lib.types.enum [ "udev" ];
  };

  config = lib.mkIfKernel config "services.udev" [ "linux" ] {
    providers.devices = {
      backend = "udev";
      readsUdevRules = true;

      daemon = "udevd";

      # trigger only queues events; settle waits for them
      coldplug = pkgs.writeShellScript "udev-coldplug" ''
        # udevd forks before its control socket exists; wait for it
        until ${cfg.package}/bin/udevadm control --reload 2>/dev/null; do
          ${lib.getExe' pkgs.coreutils "sleep"} 0.1
        done

        ${cfg.package}/bin/udevadm trigger -c add -t devices
        ${cfg.package}/bin/udevadm trigger -c add -t subsystems
      '';
      settle = "${cfg.package}/bin/udevadm settle -t 30";

      initrdSettled = [ "udev-settle" ];
    };
  };
}
