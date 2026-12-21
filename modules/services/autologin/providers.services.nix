# what services.autologin runs on its terminal, as a providers.services unit
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.autologin;
in
{
  config = lib.mkIfKernel config "services.autologin" [ "linux" ] {
    # autologin runs on tty1, so it claims `tty-tty1`, replacing the getty prompt there
    providers.services.units.tty-tty1 = {
      description = "autologin";

      # what a login session uses: its filesystems, the logger and the session tracker
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "elogind"
        "sessiond"
        "seatd"
      ];

      type.service = {
        terminal = true;

        # unlike a getty, autologin does not open the device, so the script redirects to it
        command = pkgs.writeShellScript "autologin-tty1" ''
          exec </dev/tty1 >/dev/tty1 2>&1
          exec ${lib.getExe pkgs.autologin} ${cfg.user} ${cfg.command}
        '';
      };
    };
  };
}
