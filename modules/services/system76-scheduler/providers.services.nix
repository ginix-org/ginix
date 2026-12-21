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
  config = lib.mkIfKernel config "services.system76-scheduler" [ "linux" ] {
    providers.services.units.system76-scheduler = {
      description = "system76 scheduler";

      # the bus it is reached over, and the logger
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "dbus"
      ];

      type.service = {
        command = "${lib.getExe cfg.package} daemon";

        # the daemon reloads its config without dropping process assignments
        reload = "${lib.getExe cfg.package} daemon reload";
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
