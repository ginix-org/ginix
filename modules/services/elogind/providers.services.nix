# how services.elogind runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.elogind;
in
{
  config = lib.mkIfKernel config "services.elogind" [ "linux" ] {
    providers.services.units.elogind = {
      description = "login manager";

      # the bus, which is how it is reached, the logger, and /run, where it keeps sessions.
      # Anything which wants a session tracked names this unit - a login prompt, polkit.
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "dbus"
        "syslogd"
      ];

      # read from fixed paths, so named here to restart the daemon on change
      type.service.reloadTriggers = [
        cfg.loginConf
        cfg.sleepConf
      ];

      type.service = {
        # a restart ends every session; a change applies on the next boot
        restartIfChanged = false;

        command = "${cfg.package}/libexec/elogind";

        # Ready once it owns org.freedesktop.login1, not once spawned: a login before then gets
        # no session from pam_elogind, which is optional and fails silently, so no
        # XDG_RUNTIME_DIR.
        readiness = [
          "notify"
          { waitFor.check.command = config.providers.services.lib.waitFor.bus "org.freedesktop.login1"; }
        ];
      };

      environment = {
        SYSTEMD_LOG_TARGET = "syslog";
      }
      // lib.optionalAttrs cfg.debug {
        SYSTEMD_LOG_LEVEL = "debug";
      };
    };
  };
}
