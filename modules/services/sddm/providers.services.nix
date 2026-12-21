# services.sddm as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.sddm;
in
{
  config = lib.mkIfKernel config "services.sddm" [ "linux" ] {
    providers.services.units.sddm = {
      description = "sddm display manager";

      # A greeter: filesystems, logger, bus, polkit, and the seat and session managers. sddm
      # takes a free vt from logind or seatd, so it claims no `tty-<device>` unit.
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

      type.service.command = "/run/current-system/sw/bin/sddm";
    };

    providers.services.tmpfiles.rules = [
      # Home dir of the sddm user, also contains state.conf
      {
        path = "/var/lib/sddm";
        type.directory = {
          mode = "0750";
          user = "sddm";
          group = "sddm";
        };
      }

      # This contains X11 auth files passed to Xorg and the greeter
      {
        path = "/run/sddm";
        type.directory.mode = "0711";
      }

      # auth files left in /tmp by a previous boot; often none match
      {
        type = "remove";
        path = "/tmp/sddm-auth*";
      }
      {
        type = "remove";
        path = "/tmp/xauth_*";
      }
    ];
  };
}
