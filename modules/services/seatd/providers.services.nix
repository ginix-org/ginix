# services.seatd as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.seatd;
in
{
  config = lib.mkIfKernel config "services.seatd" [ "linux" "freebsd" ] {
    providers.services.units.seatd = {
      description = "seat management daemon";

      type.service = {
        # a restart ends every session; a change applies on the next boot
        restartIfChanged = false;

        command =
          "${pkgs.seatd.bin}/bin/seatd -u root -g ${cfg.group}" + lib.optionalString cfg.debug " -l debug";

        # s6 (`-n <fd>`) where the backend supports it, otherwise the socket
        readiness = [
          { s6.flag = "-n"; }
          { waitFor.socket.path = "/run/seatd.sock"; }
        ];
      };

      # /run for its socket, and the logger
      requires = [ "tmpfiles-setup" ] ++ config.providers.services.lib.present [ "syslogd" ];
    };
  };
}
