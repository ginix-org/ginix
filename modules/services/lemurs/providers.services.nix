# services.lemurs on its terminal, as a providers.services unit
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.lemurs;
  device = "tty${toString cfg.settings.tty}";
in
{
  config = lib.mkIfKernel config "services.lemurs" [ "linux" ] {
    # replaces services.getty's default unit on this terminal
    providers.services.units."tty-${device}" = {
      description = "lemurs terminal user interface display/login manager";

      # the bus, polkit, and the seat and session managers, if present
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "dbus"
        "polkit"
        "elogind"
        "sessiond"
        "seatd"
      ];

      type.service = {
        terminal = true;

        # agetty opens the terminal and runs lemurs on it
        command = "${pkgs.util-linux}/bin/agetty -nil ${cfg.package}/bin/lemurs ${device}";
      };
    };
  };
}
