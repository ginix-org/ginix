# services.sshguard as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.sshguard;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.sshguard = {
      description = "ssh brute-force guard";

      # nftables, the logger it reads, and the network
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present [ "syslogd" ]
      ++ lib.optional (cfg.settings.BACKEND == "nft-sets") "nftables";

      # its backend scripts run nft by name
      path = [
        config.programs.coreutils.package
      ]
      ++ lib.optional (cfg.settings.BACKEND == "nft-sets") config.services.nftables.package;

      type.service = {
        etc = cfg.etcProjection;

        command = lib.getExe cfg.package;
      };

      environment = lib.optionalAttrs cfg.debug {
        SSHGUARD_DEBUG = "1";
      };
    };
  };
}
