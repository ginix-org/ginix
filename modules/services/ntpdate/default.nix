{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.ntpdate;
in
{
  imports = [ ./providers.services.nix ];

  options.services.ntpdate = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to set the system clock once at boot from NTP, with busybox's `ntpd -q`.

        For a machine whose real-time clock can lose its time - a battery run flat, a board with
        no backup cell - and which has no need for a daemon keeping it in step afterwards. One
        which does should enable `services.chrony` instead.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.busybox;
      defaultText = lib.literalExpression "pkgs.busybox";
      description = ''
        The busybox providing `ntpd` and `hwclock`.
      '';
    };

    servers = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      default = [ "pool.ntp.org" ];
      description = ''
        The NTP servers to ask, each passed as one `-p`.
      '';
    };

    writeRtc = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to write the time back to the real-time clock, in UTC, once it is set - so the
        next boot starts from it rather than from whatever the clock had reset to.
      '';
    };
  };
}
