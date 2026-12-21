# how services.acpid runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.acpid;
in
{
  config = lib.mkIfKernel config "services.acpid" [ "linux" ] {
    providers.services.units.acpid = {
      description = "acpi daemon";
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];

      # `--foreground`, so the process running is the whole of what any backend can observe
      type.service.command = "${pkgs.acpid}/bin/acpid --foreground --netlink";
    };
  };
}
