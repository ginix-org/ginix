# how services.ollama runs, as providers.services units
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
  cfg = config.services.ollama;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.ollama = {
      inherit (cfg) user group;

      description = "server for local large language models";

      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
      ];

      type.service.command = "${lib.getExe cfg.package} serve";

      # the settings are a keyValue format, so a number or a bool; an environment is strings
      environment =
        lib.mapAttrs (_: v: if lib.isBool v then lib.boolToString v else toString v) cfg.settings
        // {
          HOME = cfg.stateDir;
        };
    };

    # finit's `extra-groups` has no counterpart in the contract: every implementation drops
    # privileges with the supplementary groups out of the group database, so the GPU groups go
    # on the user instead. A user of your own has to be given them the same way.
    users.users = lib.optionalAttrs (cfg.user == "ollama") {
      ollama.extraGroups = [
        "video"
        "render"
      ];
    };

    providers.services.tmpfiles.rules = lib.optional (cfg.stateDir == "/var/lib/ollama") {
      path = cfg.stateDir;
      type.directory = {
        mode = "0750";
        inherit (cfg) user group;
      };
    };
  };
}
