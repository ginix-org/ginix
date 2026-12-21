# services.uptime-kuma as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.uptime-kuma;
in
{
  config = lib.mkIfKernel config "services.uptime-kuma" [ "linux" "freebsd" ] {
    providers.services.units.uptime-kuma = {
      inherit (cfg) user group;

      description = "uptime kuma";

      # the network (it monitors other hosts), the logger, and the firewall where there is one
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      # runit cannot bound this, and says so
      type.service.stopTimeout = lib.mkDefault 10;

      # uptime-kuma runs ping by name for its monitors
      path = [ pkgs.unixtools.ping ];

      type.service.command = lib.getExe cfg.package;

      # settings are typed (PORT is a port); environment values are strings
      environment = lib.mapAttrs (
        _: v: if lib.isBool v then lib.boolToString v else toString v
      ) cfg.settings;
    };

    providers.services.tmpfiles.rules = lib.optional (cfg.settings.DATA_DIR == "/var/lib/uptime-kuma") {
      path = cfg.settings.DATA_DIR;
      type.directory = {
        mode = "0750";
        inherit (cfg) user group;
      };
    };
  };
}
