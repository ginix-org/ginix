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
  config = lib.mkIfKernel config "services.vector" [ "linux" ] {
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
        command = "${lib.getExe cfg.package} --config-toml /etc/vector/vector.toml";

        # read from a fixed path and named nowhere else
        reloadTriggers = [ config.environment.etc."vector/vector.toml".source ];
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
