{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.niri;

  exec = config.providers.services.user.sessionCommand {
    payload = [
      (lib.getExe cfg.package)
      "--session"
    ];
    sessionEnv = config.providers.services.user.waylandSessionEnv;
    log = "niri";
  };

  sessionFile = pkgs.writeTextDir "share/wayland-sessions/niri.desktop" ''
    [Desktop Entry]
    Comment=A scrollable-tiling Wayland compositor
    DesktopNames=niri
    Exec=${exec}
    Name=Niri
    Type=Application
  '';

  udevApi = config.providers.devices.libudev;

  overrideAttrs = lib.optionalAttrs (udevApi != null) {
    eudev = udevApi;

    libinput = pkgs.libinput.override {
      udev = udevApi;
      wacomSupport = false;
    };

    # since we're recompiling go ahead and disable systemd
    withSystemd = false;
  };
in
{
  options.programs.niri = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [niri](${pkgs.niri.meta.homepage}).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.niri.override overrideAttrs;
      defaultText = lib.literalExpression "pkgs.niri";
      description = ''
        The package to use for `niri`.
      '';
    };
  };

  config = lib.mkIfKernel config "programs.niri" [ "linux" ] {
    environment.systemPackages = [
      cfg.package

      # override wayland session with one that includes absolute paths + the session launcher
      (lib.hiPrio sessionFile)
    ];

    # niri needs a GL context; niri-flake sets this default too
    hardware.graphics.enable = lib.mkDefault true;
  };
}
