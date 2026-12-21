{
  config,
  lib,
  ...
}:
let
  cfg = config.services.tiny-dfr;
in
{
  config = lib.mkIfKernel config "services.tiny-dfr" [ "linux" ] {
    providers.services.units.tiny-dfr = {
      description = "Apple Touch Bar daemon";

      # after the seat manager, since the daemon takes the Touch Bar's seat. A restart covers
      # the device going away on suspend.
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "elogind"
        "seatd"
      ];

      # exits if it cannot open the DRM device, so the restart is the retry
      type.service.command = lib.getExe cfg.package;

      # the config is read at startup only, and the command does not name it
      type.service.reloadTriggers = [ config.environment.etc."tiny-dfr/config.toml".source ];
    };
  };
}
