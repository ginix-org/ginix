{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.resolvconf;

  # Called by openresolv when a subscriber must reread resolv.conf. Runs the daemon's `reload`
  # command; a daemon without one is reported, not restarted.
  reloadable = lib.filterAttrs (
    _: unit: unit.type ? service && unit.type.service.reload != null
  ) config.providers.services.units;

  restartCmd = pkgs.writeShellScript "resolvconf-reload" ''
    case "$1" in
      ${lib.concatStringsSep "\n  " (
        lib.mapAttrsToList (name: unit: "${name}) exec ${unit.type.service.reload} ;;") reloadable
      )}
      *)
        echo "resolvconf: $1 declares no reload, so it has not been told about the new nameservers" >&2
        exit 1
        ;;
    esac
  '';

  listToValue = lib.concatMapStringsSep " " (lib.generators.mkValueStringDefault { });

  format = (pkgs.formats.keyValue { inherit listToValue; }) // {
    generate =
      name: value:
      let
        transformedValue = lib.mapAttrs (
          key: val:
          if lib.isList val then
            "'" + listToValue val + "'"
          else if lib.isBool val then
            lib.boolToString val
          else
            toString val
        ) value;
      in
      pkgs.writeText name (lib.generators.toKeyValue { } transformedValue);
  };
in
{
  imports = [
    ./providers.services.nix
    (lib.mkRenamedOptionModule [ "programs" "openresolv" ] [ "programs" "resolvconf" ])
  ];

  options.programs.resolvconf = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [resolvconf](${pkgs.openresolv.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.openresolv;
      defaultText = lib.literalExpression "pkgs.openresolv";
      description = ''
        The package to use for `resolvconf`.
      '';
    };

    settings = lib.mkOption {
      inherit (format) type;
      default = { };
      description = ''
        `resolvconf` configuration. See {manpage}`resolvconf.conf(5)`
        for additional details.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.resolvconf" [ "linux" "freebsd" ] {
    programs.resolvconf.settings = {
      interface_order = [
        "lo"
        "lo[0-9]"
      ];
      resolv_conf = "/etc/resolv.conf";
      RESTARTCMD = "${restartCmd} $1";
      libc_restart = true; # NOTE: needed until we have nscd service
    };

    environment.etc."resolvconf.conf".source = format.generate "resolvconf.conf" cfg.settings;

    environment.systemPackages = [ cfg.package ];

  };
}
