{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.ratbagd;

  # gardendevd needs libudev-garden; mdevd/keventd need libudev-zero
  udevApi =
    if config.services.gardendevd.enable then
      pkgs.libudev-garden
    else if config.services.mdevd.enable || config.services.keventd.enable then
      pkgs.libudev-zero
    else
      null;
in
{
  imports = [ ./providers.services.nix ];

  options = {
    services.ratbagd = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable [ratbagd](${pkgs.libratbag.meta.homepage}) as a system service.
        '';
      };

      package = lib.mkOption {
        type = lib.types.package;
        default =
          let
            # nixpkgs renamed `systemd` to `systemdLibs` (NixOS/nixpkgs#569816)
            args = lib.intersectAttrs (lib.functionArgs pkgs.libratbag.override) {
              systemd = config.services.elogind.package or pkgs.elogind;
              systemdLibs = config.services.elogind.package or pkgs.elogind;
              udev = udevApi;
            };
          in
          if udevApi == null then
            pkgs.libratbag
          else
            (pkgs.libratbag.override args).overrideAttrs (o: {
              mesonFlags = [
                "-Dlogind-provider=elogind"
                "-Dsystemd=false"
              ];
            });
        defaultText = lib.literalExpression "pkgs.libratbag";
        description = ''
          The package to use for `libratbag`.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.package ];
    services.udev.packages = [ cfg.package ];

  };
}
