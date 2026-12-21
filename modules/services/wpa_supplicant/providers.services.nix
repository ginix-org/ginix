# services.wpa_supplicant as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.wpa_supplicant;

  # one `-i ... -N` group per interface; nl80211, with wext as fallback
  interfaceArgs = lib.concatMapStringsSep " -N " (
    i: "-i ${i} -c ${cfg.configFile} -D nl80211,wext"
  ) cfg.interfaces;

  command = lib.concatStringsSep " " (
    [ (lib.getExe' cfg.package "wpa_supplicant") ]
    ++ lib.optional cfg.dbus "-u"
    ++ lib.optional cfg.debug "-dd"
    ++ lib.optional (cfg.interfaces != [ ]) interfaceArgs
  );
in
{
  config = lib.mkIfKernel config "services.wpa_supplicant" [ "linux" ] {
    providers.services.units.wpa_supplicant = {
      description = "wireless supplicant";

      # the bus it is on, the logger, and the firewall where there is one
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "dbus"
        "syslogd"
        "nftables"
      ];

      # for the reload; the command already names the config
      type.service.reloadTriggers = lib.optional (cfg.interfaces != [ ]) cfg.configFile;

      type.service = {
        inherit command;

        # rereads the config of interfaces it manages; ones added over D-Bus are untouched
        reload = "${lib.getExe' pkgs.procps "pkill"} -HUP -x wpa_supplicant";

        # up once it owns its bus name, so a network manager can use it
        readiness = lib.mkIf cfg.dbus {
          waitFor.check.command = config.providers.services.lib.waitFor.bus "fi.w1.wpa_supplicant1";
        };
      };
    };
  };
}
