# services.php-fpm as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.php-fpm;
in
{
  config = lib.mkIfKernel config "services.php-fpm" [ "linux" ] {
    providers.services.units.php-fpm = {
      description = "php fastcgi process manager";

      # the logger, and the firewall, if any
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      type.service = {
        command = "${cfg.package}/bin/php-fpm -y ${cfg.configFile}";

        # notify where the backend supports it
        readiness = [
          "notify"
          "fork"
        ];

        # USR2 gracefully reloads the workers; it must go to the master process
        reload = "${lib.getExe' pkgs.procps "pkill"} -USR2 -f '^php-fpm: master process'";
      };
    };

    providers.services.tmpfiles.rules = [
      {
        type = "directory";
        path = "/run/php-fpm";
      }
    ];
  };
}
