{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.networkmanager;

  format = pkgs.formats.ini { };

  configFile = format.generate "00-nixos.conf" cfg.settings;

  packages = [ cfg.package ];

  udevApi = config.providers.devices.libudev;
in
{
  imports = [
    ./providers.services.nix
    ../wpa_supplicant
  ];

  options.services.networkmanager = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [networkmanager](${pkgs.networkmanager.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.networkmanager.override (
        lib.optionalAttrs (udevApi != null) {
          withSystemd = false;
          udev = udevApi;
        }
      );
      defaultText = lib.literalExpression "pkgs.networkmanager";
      description = ''
        The package to use for `networkmanager`.
      '';
    };

    settings = lib.mkOption {
      type = lib.types.submodule {
        freeformType = format.type;
        options = {
          main.rc-manager = lib.mkOption {
            type = lib.types.enum [
              "auto"
              "file"
              "netconfig"
              "none"
              "resolvconf"
              "symlink"
              "unmanaged"
            ];
            default = "symlink";
            description = ''
              Set the `resolv.conf` management mode.
            '';
          };
        };
      };
      default = { };
      description = ''
        `networkmanager` configuration. See {manpage}`NetworkManager.conf(5)`
        for additional details.
      '';
    };

    # for providers.services.nix: a unit names the files it reads, so a change restarts it
    configFile = lib.mkOption {
      type = lib.types.raw;
      internal = true;
      readOnly = true;
      default = configFile;
      description = "The generated NetworkManager configuration.";
    };
  };

  config = lib.mkIfKernel config "services.networkmanager" [ "linux" ] {
    services.networkmanager.settings.main = lib.optionalAttrs config.programs.resolvconf.enable {
      # only with resolvconf: nixpkgs' `auto` picks it even when it is not set up
      rc-manager = lib.mkDefault "resolvconf";
    };

    # NetworkManager's wifi backend; a default, so iwd can replace it
    services.wpa_supplicant.enable = lib.mkDefault true;

    boot.kernelModules = [
      "ctr"
    ];

    environment.systemPackages = packages;
    environment.etc."NetworkManager/conf.d/00-nixos.conf".source = configFile;

    services.dbus.enable = true;
    services.dbus.packages = packages;
    providers.devices.rules.packages = packages;

    users.groups = {
      networkmanager.gid = config.ids.gids.networkmanager;
    };
  };
}
