# How programs.resolvconf runs, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.resolvconf;
in
{
  config = lib.mkIfKernel config "programs.resolvconf" [ "linux" "freebsd" ] {
    providers.services.units.resolvconf = {
      description = "update resolv.conf from the interface records";

      # before anything resolves names: turns the interface configurators' records into
      # /etc/resolv.conf (under /run, hence `tmpfiles-setup`)
      requires = [ "tmpfiles-setup" ];

      type.oneshot.command = "${lib.getExe cfg.package} -u";
    };
  };
}
