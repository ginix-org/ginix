{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.xwayland-satellite;
in
{
  imports = [ ./providers.services.nix ];

  options.programs.xwayland-satellite = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [xwayland-satellite](${pkgs.xwayland-satellite.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.xwayland-satellite;
      defaultText = lib.literalExpression "pkgs.xwayland-satellite";
      description = ''
        The package to use for `xwayland-satellite`.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.xwayland-satellite" [ "linux" ] {
    environment.systemPackages = [ cfg.package ];

    # Run once at boot by `tmpfiles-setup`: remove leftover sockets, then create the directory.

  };
}
