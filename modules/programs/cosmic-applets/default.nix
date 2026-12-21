{
  lib,
  pkgs,
  config,
  modules,
  ...
}:
let
  inherit (lib) types;
  cfg = config.programs.cosmic-applets;
  udevApi = config.providers.devices.libudev;
in
{
  options = {
    programs.cosmic-applets = {
      enable = lib.mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether to enable [cosmic-applets](${pkgs.cosmic-applets.meta.homepage}).
        '';
      };
      package = lib.mkOption {
        type = types.package;
        default = pkgs.cosmic-applets.override (
          lib.optionalAttrs (udevApi != null) {
            udev = udevApi;
            libinput = pkgs.libinput.override {
              udev = udevApi;
              wacomSupport = false;
            };
          }
        );
        defaultText = lib.literalExpression "pkgs.cosmic-applets";
        description = ''
          The package to use for `cosmic-applets`.
        '';
      };
    };
  };

  config = lib.mkIfKernel config "programs.cosmic-applets" [ "linux" ] {
    environment.systemPackages = [
      cfg.package
    ];
  };
}
