# services.system76-scheduler as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.system76-scheduler;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.system76-scheduler = {
      description = "system76 scheduler";

      # the bus, the logger, and UPower, whose on-battery status it reads at
      # startup (before it owns the name, dbus activation starts a second
      # upowerd and the unit's exits as a duplicate)
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "dbus"
        "upower"
      ];

      # restart, not `daemon reload`: that would reread the pinned projection
      type.service = {
        etc = cfg.etcProjection;

        command = "${lib.getExe cfg.package} daemon";
      };

      # it runs modprobe, and tar and xz to read the profile database
      path = with pkgs; [
        kmod
        gnutar
        xz
      ];

      environment = {
        RUST_LOG = lib.mkIf cfg.debug "system76_scheduler=debug";
      };
    };
  };
}
