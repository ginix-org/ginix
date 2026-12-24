# The hostname, and the wait for a route, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
{
  config = {
    system.commands.setHostname = {
      linux = "${lib.getExe' pkgs.nettools "hostname"} -F /etc/hostname";
      freebsd = "${lib.getExe' pkgs.freebsd.bin "hostname"} ${config.networking.hostName}";
    };

    providers.services.units.set-hostname = {
      description = "apply the configured hostname";
      type.oneshot.command = config.system.run.setHostname;

      # no requires; units that use the hostname (the logger, mDNS) require this
    };

    providers.services.units.network-online = {
      description = "wait for a default route";

      # after whatever makes a route on this machine. Only units that require this one wait
      # for the network.
      requires = config.providers.services.lib.present [
        "ifupdown-ng"
        "dhcpcd"
        "network-manager"
        "iwd"
      ];

      # Unbounded, like finit's `net/route/default`. Polls every 0.1s for 5s, then every second.
      type.oneshot.command = pkgs.writeShellScript "network-online" ''
        polls=0
        while :; do
          # no `[ -s ]`: procfs files always report size 0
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
