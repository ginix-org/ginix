{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.sissylog;
  logging = config.providers.logging;

  command = [
    "${cfg.package}/bin/sissylog"
    "%n"
  ];

  usedBy =
    lib.optional (logging.units.backend == "sissylog") "system units"
    ++ lib.mapAttrsToList (name: _: name) (
      lib.filterAttrs (_: u: u.units.backend == "sissylog") logging.users
    );
in
{
  options.services.sissylog = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether system units log to syslog with perp's `sissylog`, each line tagged with the
        unit's name. Sets {option}`providers.logging.units.backend`, which users follow by
        default.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../../../pkgs/perp { };
      defaultText = lib.literalMD "perp, from finix";
      description = ''
        The package that provides `sissylog`.
      '';
    };

    users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "alice" ];
      description = ''
        Users whose units and sessions log to syslog with `sissylog`, as themselves. Sets their
        {option}`providers.logging.users.<name>.units.backend`. Not needed for users who follow
        the system's backend.
      '';
    };
  };

  options.providers.logging.units.backend = lib.mkOption {
    type = lib.types.enum [ "sissylog" ];
  };

  config = lib.mkMerge [
    {
      providers.logging.units.implementations.sissylog = {
        system = command;
        user = _: command;
      };

      providers.logging.users = lib.genAttrs cfg.users (_: {
        units.backend = lib.mkDefault "sissylog";
      });

      assertions = [
        {
          assertion = usedBy == [ ] || logging.syslog.backend != "none";
          message = ''
            sissylog logs to syslog, and providers.logging.syslog.backend is `none`: enable a
            syslog daemon such as services.sysklogd. Used by: ${lib.concatStringsSep ", " usedBy}.
          '';
        }
      ];
    }

    (lib.mkIfKernel config "services.sissylog" [ "linux" "freebsd" ] {
      providers.logging.units.backend = lib.mkDefault "sissylog";
    })
  ];
}
