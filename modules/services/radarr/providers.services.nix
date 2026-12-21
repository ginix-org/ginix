# services.radarr as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.radarr;
  toEnvVars =
    settings:
    lib.listToAttrs (
      lib.collect (x: lib.isString x.name or false && lib.isString x.value or false) (
        lib.mapAttrsRecursive (
          path: value:
          lib.optionalAttrs (value != null) {
            name = lib.toUpper "RADARR__${lib.concatStringsSep "__" path}";
            value = toString (if lib.isBool value then lib.boolToString value else value);
          }
        ) settings
      )
    );

in
{
  config = lib.mkIfKernel config "services.radarr" [ "linux" ] {
    providers.services.units.radarr = {
      inherit (cfg) user group;

      description = "radarr";

      # the network, the logger, and the firewall where there is one
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      type.service.command = "${lib.getExe cfg.package} -nobrowser -data=${cfg.dataDir}";

      environment = toEnvVars cfg.settings;
    };

    providers.services.tmpfiles.rules = lib.optionals (cfg.dataDir == "/var/lib/radarr") [
      {
        path = cfg.dataDir;
        type.directory = {
          mode = "0750";
          inherit (cfg) user group;
        };
      }
    ];
  };
}
