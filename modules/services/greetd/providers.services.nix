# services.greetd as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.greetd;
in
{
  config = lib.mkIfKernel config "services.greetd" [ "linux" ] {
    providers.services.units.greetd = {
      description = "greeter daemon";
      # Not restarted on switch: that would end every session, including the one running the
      # switch. Restart it by hand or reboot.
      type.service.restartIfChanged = false;

      # a compositor needs the seat manager's socket, which is its readiness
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

      type.service.command = "${pkgs.greetd}/bin/greetd --config ${cfg.configFile}";
    };

    providers.services.tmpfiles.rules = [
      {
        path = "/var/cache/tuigreet";
        type.directory = {
          user = "greeter";
          group = "greeter";
        };
      }
    ];
  };
}
