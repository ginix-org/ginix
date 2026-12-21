# services.tzupdate as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.tzupdate;
in
{
  config = lib.mkIfKernel config "services.tzupdate" [ "linux" ] {
    providers.services.units.tzupdate = {
      description = "timezone update service";

      # the network, which it asks where it is, and the logger
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
      ];

      type.oneshot.command = "${cfg.package}/bin/tzupdate -z ${pkgs.tzdata}/share/zoneinfo -d /dev/null";

      environment = {
        RUST_LOG = lib.mkIf cfg.debug "debug";
      };
    };
  };
}
