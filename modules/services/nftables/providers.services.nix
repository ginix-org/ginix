# services.nftables as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.nftables;
in
{
  config = lib.mkIfKernel config "services.nftables" [ "linux" ] {
    providers.services.units.nftables = {
      description = "load the firewall ruleset";

      # as early as possible, so no interface is up unfiltered. `tmpfiles-setup` creates the
      # state file the ruleset includes.
      requires = [ "tmpfiles-setup" ];

      type.oneshot.command = cfg.startScript;
    };

    providers.services.units.nftables-flush = {
      description = "unload the firewall ruleset";
      type.shutdown.command = cfg.stopScript;
    };

    providers.services.tmpfiles.rules = [
      {
        path = "/run/nftables";
        type.directory.mode = "0700";
      }

      # created if missing and never truncated: the ruleset includes it, and it holds the
      # deletions for the loaded ruleset
      {
        path = cfg.stateFile;
        type.file.mode = "0600";
      }
    ];
  };
}
