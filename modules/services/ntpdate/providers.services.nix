# how services.ntpdate runs, as providers.services units
#
# Separated from the module's own options and configuration so that what this module asks of
# the service contract is in one place, the same way a module implementing a `providers.*`
# contract keeps its implementation in a file named for it.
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
  config = lib.mkIf cfg.enable {
    providers.services.units.ntpdate = {
      description = "set the system clock from ntp";

      # it asks the network, so it waits for a route; the logger and the firewall where there
      # are those.
      requires = [
        "network-online"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      # No bound and no retries of its own: `network-online` holds it until there is a route,
      # and `ntpd -q` retries a failed lookup or an unanswered query by itself and exits only
      # once the clock is set. A machine which joins a network late gets its clock set then,
      # rather than left wrong until the next boot.
      #
      # A failure it cannot retry - a socket it cannot bind - fails the unit, and the rtc is
      # left alone rather than given a time nobody set.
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
