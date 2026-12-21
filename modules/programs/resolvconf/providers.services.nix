# How programs.resolvconf runs, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.resolvconf;

  # openresolv reads its configuration only from /etc/resolvconf.conf;
  # base covers the reload commands resolvconf execs
  projection = config.system.build.etcProjection {
    base = true;
    links."resolvconf.conf" = cfg.confFile;
  };
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.resolvconf = {
      description = "update resolv.conf from the interface records";

      # before anything resolves names: turns the interface configurators' records into
      # /run/resolvconf/resolv.conf, which /etc/resolv.conf links to (hence `tmpfiles-setup`)
      requires = [ "tmpfiles-setup" ];

      type.oneshot = {
        command = "${lib.getExe cfg.package} -u";
        etc = projection;
      };
    };

    # the live file's directory, and the global name for everything not projected
    providers.services.tmpfiles.rules = [
      {
        path = "/run/resolvconf";
        type.directory.mode = "0755";
      }
      {
        path = "/etc/resolv.conf";
        type.symlink.argument = "/run/resolvconf/resolv.conf";
      }
    ];
  };
}
