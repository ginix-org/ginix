# services.ollama as providers.services units
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.ollama;
in
{
  config = lib.mkIfKernel config "services.ollama" [ "linux" ] {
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

      # settings may be numbers or bools; the environment takes strings
      environment =
        lib.mapAttrs (_: v: if lib.isBool v then lib.boolToString v else toString v) cfg.settings
        // {
          HOME = cfg.stateDir;
        };
    };

    # supplementary groups come from the group database, so a custom user needs these too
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
