{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.labwc;

  sessionFile = pkgs.writeTextDir "share/wayland-sessions/labwc.desktop" ''
    [Desktop Entry]
    Comment=A wayland stacking compositor
    DesktopNames=labwc;wlroots
    Exec=${
      config.providers.services.user.sessionCommand {
        payload = [ (lib.getExe cfg.package) ] ++ cfg.extraArgs;
        sessionEnv = config.providers.services.user.waylandSessionEnv;
        log = "labwc";
      }
    }
    Icon=labwc
    Name=labwc
    Type=Application
  '';

  udevApi = config.providers.devices.libudev;

  libinput = pkgs.libinput.override (
    lib.optionalAttrs (udevApi != null) {
      udev = udevApi;
      wacomSupport = false;
    }
  );
in
{
  options.programs.labwc = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [labwc](${pkgs.labwc.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.labwc.override (
        o:
        let
          wlrootsAttr = lib.head (lib.filter (lib.hasPrefix "wlroots") (lib.attrNames o));
        in
        {
          inherit libinput;
          ${wlrootsAttr} = o.${wlrootsAttr}.override { inherit libinput; };
          # since we're recompiling go ahead and disable systemd
          ${if udevApi != null then "enableSystemd" else null} = false;
        }
      );
      defaultText = lib.literalExpression "pkgs.labwc";
      description = ''
        The package to use for `labwc`.
      '';
    };

    extraArgs = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = ''
        Additional arguments to pass to `labwc`. See {manpage}`labwc(1)`
        for additional details.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.labwc" [ "linux" ] {
    environment.systemPackages = [
      cfg.package

      # override wayland session with one that includes absolute paths + the session launcher
      (lib.hiPrio sessionFile)
    ];
  };
}
