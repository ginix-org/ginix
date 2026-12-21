# services.victorialogs as providers.services units.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.victorialogs;
in
{
  config = lib.mkIfKernel config "services.victorialogs" [ "linux" "freebsd" ] {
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
