{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.getty;
  # ESC byte via JSON's \u escape
  esc = builtins.fromJSON ''"\u001b"'';

  loginLib = import ./login.nix { inherit pkgs lib; };

  # a getty's argument syntax: a function, or the name of one login.nix provides
  argsType =
    with lib.types;
    coercedTo (enum (lib.attrNames loginLib.args)) (name: loginLib.args.${name}) (
      functionTo (listOf str)
    );
in
{
  imports = [ ./providers.services.nix ];

  options.services.getty = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable `getty`.
      '';
    };

    package = lib.mkOption {
      type = with lib.types; nullOr package;
      default = null;
      description = ''
        The package to use for `getty`.
      '';
      example = lib.literalExpression ''
        pkgs.util-linux // {
          mainProgram = "agetty";
        };
      '';
    };

    args = lib.mkOption {
      type = argsType;
      default = "agetty";
      description = ''
        How {option}`services.getty.package` is invoked: `"agetty"`, `"busybox"`, or a function
        from `{ device, login, autologin, extraArgs }` to its argument list. Must match the
        package.

        `autologin` is a user name or `null`. A getty without autologin should throw when it is
        set.
      '';
      example = lib.literalExpression ''
        {
          package = pkgs.busybox // { meta.mainProgram = "getty"; };
          args = "busybox";
        }
      '';
    };

    extraArgs = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      description = ''
        Additional arguments to pass to {option}`services.getty.package`.
      '';
    };

    ttys = lib.mkOption {
      type = with lib.types; listOf str;
      default = [
        "tty1"
        "tty2"
        "tty3"
        "tty4"
        "tty5"
        "tty6"
      ];
      description = ''
        The list of tty devices on which to start a login prompt.

        Each is the unit `tty-<device>`, defined at `mkDefault`. Anything else that runs on a
        terminal, such as a display manager, claims it by defining that unit.
      '';
    };

    autologinUser = lib.mkOption {
      type = with lib.types; nullOr str;
      default = null;
      example = "bella";
      description = ''
        A user to log in as on the first of {option}`ttys`, with no password.

        Anyone with physical access gets that user's session.
      '';
    };
  };

  config = lib.mkIfKernel config "services.getty" [ "linux" ] {
    environment.etc.issue = lib.mkDefault {
      text = ''

        ${esc}[1;32m<<< welcome to finix >>>${esc}[0m

      '';
    };

  };
}
