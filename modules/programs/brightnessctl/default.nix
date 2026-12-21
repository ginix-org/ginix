{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.brightnessctl;

  package = pkgs.callPackage ./package.nix { };
in
{
  options.programs.brightnessctl = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [brightnessctl](${pkgs.brightnessctl.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = package.override {
        logindSupport = config.services.elogind.enable;
        udevSupport = config.providers.devices.readsUdevRules;

        systemdLibs = config.services.elogind.package;
      };
      defaultText = lib.literalExpression ''
        pkgs.brightnessctl.override {
          logindSupport = config.services.elogind.enable;
          udevSupport = config.providers.devices.readsUdevRules;

          systemdLibs = config.services.elogind.package;
        }
      '';
      description = ''
        The package to use for `brightnessctl`.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.brightnessctl" [ "linux" ] {
    environment.systemPackages = [ cfg.package ];

    providers.devices.rules.packages = [ cfg.package ];
    # mirrors the package's 90-brightnessctl.rules
    providers.devices.rules.attributes = {
      backlight = {
        match.subsystem = "backlight";
        attribute = "brightness";
        group = "video";
        mode = "g+w";
        fallback = true;
      };
      leds = {
        match.subsystem = "leds";
        attribute = "brightness";
        group = "input";
        mode = "g+w";
        fallback = true;
      };
    };
  };
}
