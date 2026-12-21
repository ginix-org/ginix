# tiny-dfr draws the Touch Bar on Apple laptops and turns taps on it into key events.
#
# The package's udev rules move the Touch Bar off seat0. Its systemd device activation does
# not apply here; the daemon is an ordinary supervised unit.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.tiny-dfr;
  format = pkgs.formats.toml { };
  configFile = format.generate "config.toml" cfg.settings;
in
{
  imports = [ ./providers.services.nix ];

  options.services.tiny-dfr = {
    enable = lib.mkEnableOption "tiny-dfr, a Touch Bar daemon for Apple laptops";

    package = lib.mkPackageOption pkgs "tiny-dfr" { };

    settings = lib.mkOption {
      inherit (format) type;
      default = { };
      description = ''
        Configuration for tiny-dfr, rendered to `/etc/tiny-dfr/config.toml`. See
        [the example configuration](https://github.com/WhatAmISupposedToPutHere/tiny-dfr/blob/master/share/tiny-dfr/config.toml)
        for what it takes.

        Icons named here are looked up in `/etc/tiny-dfr` before the package's own share
        directory, so a button can be given an icon of its own by writing the file there
        through {option}`environment.etc`.
      '';
      example = lib.literalExpression ''
        {
          MediaLayerDefault = true;
          ShowButtonOutlines = false;
        }
      '';
    };
  };

  config = lib.mkIfKernel config "services.tiny-dfr" [ "linux" ] {
    # the package's rules: seat assignment, and the usb configuration for the T2 bridge
    providers.devices.rules.packages = [ cfg.package ];

    environment.etc."tiny-dfr/config.toml".source = configFile;
  };
}
