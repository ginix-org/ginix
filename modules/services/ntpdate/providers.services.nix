# services.ntpdate as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.ntpdate;
  bb = applet: "${cfg.package}/bin/${applet}";

  peers = lib.escapeShellArgs (
    lib.concatMap (s: [
      "-p"
      s
    ]) cfg.servers
  );
in
{
  config = lib.mkIfKernel config "services.ntpdate" [ "linux" ] {
    providers.services.units.ntpdate = {
      description = "set the system clock from ntp";

      # a route, the logger, and the firewall, if any
      requires = [
        "network-online"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      # no timeout: `ntpd -q` retries until the clock is set. The rtc is written only on success.
      type.oneshot.command = pkgs.writeShellScript "ntpdate" ''
        ${bb "ntpd"} -n -q ${peers} || exit
        ${lib.optionalString cfg.writeRtc ''
          if [ -e /dev/rtc0 ] || [ -e /dev/rtc ]; then
            ${bb "hwclock"} -w -u || echo "ntpdate: could not write the rtc" >&2
          fi
        ''}
      '';
    };
  };
}
