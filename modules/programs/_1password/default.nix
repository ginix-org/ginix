{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs._1password;
in
{
  options.programs._1password = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable the [1Password](${pkgs._1password-cli.meta.homepage}) CLI.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs._1password-cli;
      defaultText = lib.literalExpression "pkgs._1password-cli";
      description = ''
        The package to use for `op`.
      '';
    };
  };

  config = lib.mkIfKernel config "programs._1password" [ "linux" ] {
    environment.systemPackages = [ cfg.package ];

    # fixed gid: 1Password refuses to run if its group is not above 1000
    users.groups.onepassword-cli.gid = config.ids.gids.onepassword-cli;

    # setgid, not setuid: `op` proves to the app it is the installed binary by its group
    security.wrappers.op = {
      source = "${cfg.package}/bin/op";
      owner = "root";
      group = "onepassword-cli";
      setuid = false;
      setgid = true;
    };
  };
}
