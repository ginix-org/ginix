# services.postgresql as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.postgresql // {
    user = "postgres";
    group = "postgres";
  };
in
{
  config = lib.mkIfKernel config "services.postgresql" [ "linux" "freebsd" ] {
    providers.services.units.postgresql-initdb = lib.mkIf cfg.initdb.enable {
      description = "create the postgresql cluster";

      inherit (cfg) user group;
      # the data directory, which is on a mounted filesystem
      requires = [ "tmpfiles-setup" ];

      type.oneshot.command = pkgs.writeShellScript "postgresql-initdb.sh" ''
        if [ ! -f "${cfg.dataDir}/PG_VERSION" ]; then
          ${lib.getExe' cfg.package "initdb"} ${lib.escapeShellArgs cfg.initdb.extraArgs} ${cfg.dataDir}
        fi
      '';
    };

    providers.services.units.postgresql = {
      description = "postgresql database service";

      inherit (cfg) user group;

      # the cluster, its directories, the logger, and the firewall where there is one
      requires = [
        "tmpfiles-setup"
      ]
      ++ lib.optional cfg.initdb.enable "postgresql-initdb"
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      # a shutdown checkpoint can take minutes; killing it forces recovery
      type.service.stopTimeout = 120;

      type.service = {
        command = "${lib.getExe' cfg.package "postgres"} " + lib.escapeShellArgs cfg.extraArgs;

        # SIGHUP rereads the configuration. Not `pg_ctl reload`, which refuses to run as root.
        reload = "${lib.getExe' pkgs.coreutils "kill"} -HUP \"$(${lib.getExe' pkgs.coreutils "head"} -n1 ${cfg.dataDir}/postmaster.pid)\"";
      };

      path = [ cfg.package ];
    };

    providers.services.tmpfiles.rules = [
      {
        path = "/run/postgresql";
        type.directory = { inherit (cfg) user group; };
      }
    ]
    ++ lib.optionals (cfg.dataDir == "/var/lib/postgresql/${cfg.package.psqlSchema}") (
      map
        (path: {
          inherit path;
          type.directory = {
            mode = "0750";
            inherit (cfg) user group;
          };
        })
        [
          "/var/lib/postgresql"
          "/var/lib/postgresql/${cfg.package.psqlSchema}"
        ]
    );
  };
}
