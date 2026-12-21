{
  lib,
  pkgs,
  config,
  ...
}:
let
  inherit (lib) types;
  cfg = config.programs.cosmic-workspaces-epoch;
  udevApi = config.providers.devices.libudev;
  libinput = pkgs.libinput.override {
    udev = udevApi;
    wacomSupport = false;
  };
in
{
  options.programs.cosmic-workspaces-epoch = {
    enable = lib.mkOption {
      type = types.bool;
      default = false;
      description = ''
        Whether to enable [cosmic-workspaces-epoch](${pkgs.cosmic-workspaces-epoch.meta.homepage}).
      '';
    };
    package = lib.mkOption {
      type = types.package;
      default = pkgs.cosmic-workspaces-epoch.override (
        lib.optionalAttrs (udevApi != null) {
          udev = udevApi;
          inherit libinput;
        }
      );
      defaultText = lib.literalExpression "pkgs.cosmic-workspaces-epoch";
      description = ''
        The package to use for `cosmic-workspaces-epoch`.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.cosmic-workspaces-epoch" [ "linux" ] {
    environment.systemPackages = [ cfg.package ];
  };
}
