# how services.victorialogs runs, as providers.services units
#
# Separated from the module's own options and configuration so that what this module asks of
# the service contract is in one place, the same way a module implementing a `providers.*`
# contract keeps its implementation in a file named for it.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.victorialogs;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.victorialogs = {
      inherit (cfg) user group;

      description = "victorialogs log database";

      # the logger, and the firewall where there is one, since this is the machine listening
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      type.service.command = "${lib.getExe cfg.package} " + lib.escapeShellArgs cfg.extraArgs;
    };

    providers.services.tmpfiles.rules = lib.optional (cfg.dataDir == "/var/lib/victorialogs") {
      path = cfg.dataDir;
      type.directory = {
        mode = "0700";
        inherit (cfg) user group;
      };
    };
  };
}
