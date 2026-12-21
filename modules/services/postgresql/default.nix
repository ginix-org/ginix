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

  format = pkgs.formats.keyValue {
    mkKeyValue = lib.generators.mkKeyValueDefault {
      mkValueString =
        v: if lib.isString v || lib.isPath v then "'${v}'" else lib.generators.mkValueStringDefault { } v;
    } " = ";
  };

  hbaFile = pkgs.writeText "pg_hba.conf" cfg.authentication;
  identFile = pkgs.writeText "pg_ident.conf" cfg.identity;
  configFile = format.generate "postgresql.conf" cfg.settings;
in
{
  imports = [ ./providers.services.nix ];

  options.services.postgresql = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [postgresql](${pkgs.postgresql.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      description = ''
        The package to use for `postgresql`.
      '';
    };

    extraArgs = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = ''
        Additional arguments to pass to `postgresql`. See {manpage}`postgres(1)`
        for additional details.
      '';
    };

    dataDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/postgresql/${cfg.package.psqlSchema}";
      defaultText = lib.literalExpression ''"/var/lib/postgresql/''${config.services.postgresql.package.psqlSchema}"'';
      description = ''
        The directory used to store all `postgresql` data.

        ::: {.note}
        If left as the default value this directory will automatically be created on
        system activation, otherwise you are responsible for ensuring the directory exists
        with appropriate ownership and permissions before the `postgresql` service starts.
        :::
      '';
    };

    settings = lib.mkOption {
      inherit (format) type;
      default = { };
      description = ''
        `postgresql` configuration. See [upstream documentation](https://www.postgresql.org/docs/current/config-setting.html#CONFIG-SETTING-CONFIGURATION-FILE)
        for additional details.
      '';
    };

    authentication = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = ''
        `postgresql` client authentication configuration. See [upstream documentation](https://www.postgresql.org/docs/current/auth-pg-hba-conf.html)
        for additional details.
      '';
    };

    identity = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = ''
        `postgresql` user name maps configuration. See [upstream documentation](https://www.postgresql.org/docs/current/auth-username-maps.html)
        for additional details.
      '';
    };

    initdb = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether to create a new `postgresql` database cluster.
        '';
      };

      extraArgs = lib.mkOption {
        type = with lib.types; listOf str;
        default = [ ];
        description = ''
          Additional arguments to pass to `initdb`. See {manpage}`initdb(1)`
          for additional details.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    services.postgresql.initdb.extraArgs = [ "--allow-group-access" ];
    services.postgresql.extraArgs = [
      "--config-file=${configFile}"
    ];
    services.postgresql.settings = {
      data_directory = lib.mkForce cfg.dataDir;
      hba_file = "${hbaFile}";
      ident_file = "${identFile}";
      log_destination = "syslog";

      # drop redundant timestamp and pid
      log_line_prefix = lib.mkDefault "";
    };
    services.postgresql.authentication = lib.mkBefore ''
      # TYPE  DATABASE        USER            ADDRESS                 METHOD
      local   all             postgres        peer                    map=postgres
    '';
    services.postgresql.identity = lib.mkBefore ''
      # MAPNAME       SYSTEM-USERNAME      DATABASE-USERNAME
      postgres        ${cfg.user}             postgres
    '';

    environment.systemPackages = [ cfg.package ];

    users.users.${cfg.user} = {
      name = cfg.user;
      inherit (cfg) group;
      home = cfg.dataDir;
      uid = config.ids.uids.postgres;
    };

    users.groups.${cfg.group} = {
      gid = config.ids.gids.postgres;
    };

  };
}
