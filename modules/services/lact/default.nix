{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.lact;

  format = pkgs.formats.yaml { };
in
{
  imports = [ ./providers.services.nix ];

  options.services.lact = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [lact](${pkgs.lact.meta.homepage}) as a system service,
        for monitoring, configuring and overclocking GPUs.

        On an AMD GPU, overclocking also wants the driver's overdrive mode - see
        [LACT's wiki](https://github.com/ilya-zlobintsev/LACT/wiki/Overclocking-(AMD)).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.lact;
      defaultText = lib.literalExpression "pkgs.lact";
      description = ''
        The package to use for `lact`.
      '';
    };

    settings = lib.mkOption {
      type = lib.types.submodule {
        freeformType = format.type;
      };
      default = { };
      description = ''
        `lact` configuration, written to {file}`/etc/lact/config.yaml`. To find values, leave
        this empty, set them in the GUI and read the file.

        ::: {.note}
        Setting anything here makes the file read-only, so the GUI cannot change it.
        :::
      '';
    };
  };

  config = lib.mkIfKernel config "services.lact" [ "linux" ] {
    environment.systemPackages = [ cfg.package ];

    # unset when empty, so the daemon owns the file and the GUI can write it
    environment.etc."lact/config.yaml" = lib.mkIf (cfg.settings != { }) {
      source = format.generate "lact-config.yaml" cfg.settings;
    };
  };
}
