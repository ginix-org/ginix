# services.mariadb as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.mariadb;
  mysqldOptions = "--user=${cfg.user} --datadir=${cfg.dataDir} --basedir=${cfg.package}";

in
{
  config = lib.mkIfKernel config "services.mariadb" [ "linux" ] {
    providers.services.units.mariadb-init = {
      inherit (cfg) user group;

      description = "mariadb database init";

      # the data directory; the server unit requires this one
      requires = [ "tmpfiles-setup" ];

      type.oneshot.command = pkgs.writeShellApplication {
        name = "mariadb-init.sh";
        runtimeInputs = [
          config.programs.coreutils.package
          pkgs.nettools
          pkgs.gnused
        ];
        text = ''
          if ! test -e '${cfg.dataDir}/mysql'; then
            ${cfg.package}/bin/mysql_install_db --defaults-file=/etc/my.cnf ${mysqldOptions}
            touch '${cfg.dataDir}/mysql_init'
          fi
        '';
      };
    };

    providers.services.units.mariadb = {
      inherit (cfg) user group;

      description = "mariadb database service";

      # the database, the logger, and the firewall, if any
      requires = [
        "tmpfiles-setup"
        "mariadb-init"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      # time to flush the buffer pool
      type.service.stopTimeout = 120;

      type.service = {
        command = "${cfg.package}/bin/mysqld --defaults-file=/etc/my.cnf ${mysqldOptions}";

        # notify where the backend supports it
        readiness = [
          "notify"
          "fork"
        ];
      };
    };

    providers.services.tmpfiles.rules =
      lib.concatMap
        (
          { path, mode }:
          [
            {
              inherit path;
              type.directory = {
                inherit mode;
                inherit (cfg) user group;
              };
            }
            {
              inherit path;
              type.permissions = {
                inherit mode;
                inherit (cfg) user group;
                recursive = true;
              };
            }
          ]
        )
        [
          {
            path = cfg.dataDir;
            mode = "0700";
          }
          {
            path = "/run/mysqld";
            mode = "0755";
          }
        ];
  };
}
