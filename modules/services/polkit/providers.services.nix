# services.polkit as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.polkit;
in
{
  # the agent, in every user's tree, as a submodule extension: listing the users would recurse
  options.providers.services.users = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        config.units.polkit-agent = lib.mkIf (cfg.enable && cfg.agent.enable) {
          description = "polkit authentication agent";
          type.service.command = cfg.agent.command;
        };
      }
    );
  };

  config = lib.mkIfKernel config "services.polkit" [ "linux" ] {
    providers.services.units.polkit = {
      description = "policykit authorization manager";

      # the bus, the logger, and the session trackers polkit asks about active sessions
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "dbus"
        "syslogd"
        "elogind"
        "sessiond"
      ];

      type.service.command =
        "${cfg.package.out}/lib/polkit-1/polkitd --no-debug --replace "
        + lib.optionalString cfg.debug "--log-level=debug";
    };
  };
}
