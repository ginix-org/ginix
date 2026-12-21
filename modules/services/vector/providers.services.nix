# services.vector as providers.services units.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.vector;
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.vector = {
      inherit (cfg) user group;

      description = "observability data pipeline";

      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
      ];

      type.service = {
        command = "${lib.getExe cfg.package} --config-toml ${cfg.configFile}";
      };

      environment = lib.optionalAttrs cfg.debug {
        VECTOR_LOG = "debug";
      };
    };

    providers.services.tmpfiles.rules = lib.optional (cfg.dataDir == "/var/lib/vector") {
      path = cfg.dataDir;
      type.directory = {
        mode = "0700";
        inherit (cfg) user group;
      };
    };
  };
}
