{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.illum;

  udevApi = config.providers.devices.libudev;
in
{
  imports = [ ./providers.services.nix ];

  options.services.illum = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [illum](${pkgs.illum.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.illum.override (
        lib.optionalAttrs (udevApi != null) {
          udev = udevApi;
        }
      );
      defaultText = lib.literalExpression "pkgs.illum";
      description = ''
        The package to use for `illum`.
      '';
    };
  };

  config = lib.mkIfKernel config "services.illum" [ "linux" ] {
  };
}
