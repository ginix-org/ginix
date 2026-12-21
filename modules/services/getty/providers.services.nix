# what services.getty runs on each terminal, as providers.services units
#
# Each tty is a unit named `tty-<device>`, defined at `mkDefault`. A display manager or
# autologin claims a terminal by defining that unit; two claims conflict at merge.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.getty;

  loginLib = import ./login.nix { inherit pkgs lib; };

  commandFor =
    device: autologin:
    loginLib.commandFor {
      inherit device autologin;
      inherit (cfg) package args extraArgs;
    };

  # autologin takes the first tty at normal priority, overriding the prompt there
  autologinDevice = if cfg.autologinUser != null then lib.head cfg.ttys else null;
in
{
  config = lib.mkIfKernel config "services.getty" [ "linux" ] {
    providers.services.units = lib.genAttrs (map (device: "tty-${device}") cfg.ttys) (
      unit:
      let
        device = lib.removePrefix "tty-" unit;
      in
      {
        # above the contract's default, below any definition, so a display manager replaces it
        description = lib.mkOverride 900 "getty on /dev/${device}";

        # what a login session uses: its filesystems, the logger and the session tracker
        requires = lib.mkDefault (
          [ "tmpfiles-setup" ]
          ++ config.providers.services.lib.present [
            "syslogd"
            "elogind"
            "sessiond"
            "seatd"
          ]
        );

        type.service = {
          # the program owns the terminal; capturing its output breaks login
          terminal = true;

          command =
            if device == autologinDevice then
              # the getty's own `args` says how it logs a user in, or throws if it cannot -
              # busybox's has no autologin at all
              commandFor device cfg.autologinUser
            else
              lib.mkDefault (commandFor device null);
        };
      }
      // lib.optionalAttrs (device == autologinDevice) {
        description = "autologin as ${cfg.autologinUser} on /dev/${device}";
      }
    );
  };
}
