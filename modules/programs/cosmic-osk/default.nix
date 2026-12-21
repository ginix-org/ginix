{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.programs.cosmic-osk;
  inherit (lib) types;

  udevApi = config.providers.devices.libudev;
in
{
  options.programs.cosmic-osk = {
    enable = lib.mkOption {
      type = types.bool;
      default = false;
      description = ''
        Whether to enable [cosmic-osk](${pkgs.cosmic-osk.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = types.package;
      default = pkgs.cosmic-osk.override (
        lib.optionalAttrs (udevApi != null) {
          udev = udevApi;
        }
      );
      defaultText = lib.literalExpression "pkgs.cosmic-osk";
      description = ''
        The package to use for `cosmic-osk`.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.cosmic-osk" [ "linux" ] {
    environment.systemPackages = [ cfg.package ];
  };
}
