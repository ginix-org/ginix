{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.umbriel;

  sessionFile = pkgs.writeTextDir "share/wayland-sessions/umbriel.desktop" ''
    [Desktop Entry]
    Comment=Umbrel, a Wayland compositor built on wlroots and SceneFX
    DesktopNames=umbriel
    Exec=${
      config.providers.services.user.sessionCommand {
        payload = [ (lib.getExe' cfg.package "start-umbriel") ];
        sessionEnv = config.providers.services.user.waylandSessionEnv;
        log = "umbriel";
      }
    }
    Name=Umbriel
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
  options.programs.umbriel = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [umbriel](${pkgs.umbriel.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.umbriel.override (
        o:
        let
          wlrootsAttrs = lib.head (lib.filter (lib.hasPrefix "wlroots") (lib.attrNames o));
        in
        {
          inherit libinput;
          ${wlrootsAttrs} = o.${wlrootsAttrs}.override { inherit libinput; };
        }
      );
      defaultText = lib.literalExpression "pkgs.umbriel";
      description = ''
        The package to use for `umbriel`.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.umbriel" [ "linux" ] {
    environment.systemPackages = [
      cfg.package

      # override wayland session with one that includes absolute paths + the session launcher
      (lib.hiPrio sessionFile)
    ];
  };
}
