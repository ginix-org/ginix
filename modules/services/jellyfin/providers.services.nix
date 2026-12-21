# services.jellyfin as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.jellyfin;
in
{
  config = lib.mkIfKernel config "services.jellyfin" [ "linux" ] {
    providers.services.units.jellyfin = {
      inherit (cfg) user group;

      description = "jellyfin media server";
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      type.service.command = "${lib.getExe cfg.package} --datadir ${cfg.dataDir} --configdir ${cfg.dataDir}/config --cachedir /var/cache/jellyfin --logdir /var/log/jellyfin";
    };

    users.users = lib.optionalAttrs (cfg.user == "jellyfin") {
      jellyfin = {
        inherit (cfg) group;

        isSystemUser = true;
      };
    };

    providers.services.tmpfiles.rules =
      let
        owned = mode: path: {
          inherit path;
          type.directory = {
            inherit mode;
            inherit (cfg) user group;
          };
        };
      in
      [
        (owned "0700" "/var/cache/jellyfin")
        (owned "0750" "/var/log/jellyfin")
      ]
      ++ lib.optionals (cfg.dataDir == "/var/lib/jellyfin") [
        (owned "0700" cfg.dataDir)
        (owned "0700" "${cfg.dataDir}/config")
      ];
  };
}
