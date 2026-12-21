# how services.fcron runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.fcron;
  systab = pkgs.writeText "systab" (lib.concatStringsSep "\n" cfg.systab);

in
{
  config = lib.mkIfKernel config "services.fcron" [ "linux" ] {
    providers.services.units.fcrontab = {
      description = "reload fcrontab";

      # the setuid wrappers
      requires = [
        "tmpfiles-setup"
        "suid-sgid-wrappers"
      ];

      # fcrontab runs fcron's own helpers by name
      path = [ cfg.package ];

      # still a script, for the redirection: a command is exec'd, not run through a shell
      # https://github.com/NixOS/nixpkgs/issues/25072
      type.oneshot.command = pkgs.writeShellScript "fcrontab-reload" ''
        exec ${cfg.package}/bin/fcrontab -u systab - < ${systab}
      '';
    };

    providers.services.units.fcron = {
      description = "fcron daemon";

      # not after `fcrontab`: fcron reloads a changed systab itself
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      # `--foreground`, so the process running is all any backend can observe
      type.service.command = "${cfg.package}/bin/fcron --foreground " + lib.escapeShellArgs cfg.extraArgs;
    };

    providers.services.tmpfiles.rules = lib.optional (cfg.settings.fcrontabs == "/var/spool/fcron") {
      path = cfg.settings.fcrontabs;
      type.directory = {
        mode = "0770";
        user = "fcron";
        group = "fcron";
      };
    };
  };
}
