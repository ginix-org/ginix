# the hostname and the wait for a route, as providers.services units
#
# Separated from the module's own options and configuration so that what it asks of the
# contract is in one place, the same way a module implementing a `providers.*` contract keeps
# its implementation in a file named for it.
{
  config,
  pkgs,
  lib,
  ...
}:
{
  config = {
    providers.services.units.set-hostname = {
      description = "apply the configured hostname";
      type.oneshot.command = "${lib.getExe' pkgs.nettools "hostname"} -F /etc/hostname";

      # requires nothing, so it starts with the boot. Anything which logs or announces the
      # name - the logger, mDNS - names this unit.
    };

    providers.services.units.network-online = {
      description = "wait for a default route";

      # after whichever of the things that make a route this machine has, since a wait which
      # starts before them cannot observe what it is waiting for.
      #
      # It once ran a tier ahead of dhcpcd and iwd - so it ran before anything had tried to bring
      # a link up, could only pass on a machine which already had a route, and on a wireless one
      # spent its whole bound and gave up every boot. That made it two things at once: a wait
      # which could not observe what it was waiting for, and a delay in front of everything
      # later, including a login prompt.
      #
      # Nothing waits for it unless it says so, so a unit which genuinely needs a route still
      # waits, and nothing which merely needs a session does.
      requires = config.providers.services.lib.present [
        "ifupdown-ng"
        "dhcpcd"
        "network-manager"
        "iwd"
      ];

      # Unbounded, as finit's `net/route/default` is: a unit which requires this one starts when
      # there is a route and not before, however long that takes. It used to give up after five
      # seconds and exit 0, which let everything behind it start without a network and fail in
      # its own way - tzupdate and ntpdate asking a resolver that was not there yet.
      #
      # Polled every tenth of a second for the first five, where a lease on a network which is
      # there arrives, and every second after that, so a machine which stays offline is not
      # woken ten times a second for as long as it does.
      type.oneshot.command = pkgs.writeShellScript "network-online" ''
        polls=0
        while :; do
          # grep alone, with no `[ -s ]` in front of it: procfs reports every file as empty, so
          # that test is false whatever the table holds - which is how this went on passing on
          # no machine at all while it was bounded, and spent its whole five seconds on every one.
          if ${lib.getExe' pkgs.gnugrep "grep"} -qsE '^[^	]+	00000000	' /proc/net/route; then
            exit 0
          fi

          if [ "$polls" -lt 50 ]; then
            polls=$((polls + 1))
            ${lib.getExe' pkgs.coreutils "sleep"} 0.1
          else
            ${lib.getExe' pkgs.coreutils "sleep"} 1
          fi
        done
      '';
    };
  };
}
