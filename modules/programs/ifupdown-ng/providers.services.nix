# How programs.ifupdown-ng runs, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.programs.ifupdown-ng;

  # units read projected copies of the farm-linked files; executors
  # inherit the namespace and read wireguard/ppp/resolver files too
  projection = config.system.build.etcProjection {
    base = true;
    entryPrefixes = [
      "wireguard/"
      "ppp/"
    ];
    links = {
      "network/ifupdown-ng.conf" = cfg.confFile;
      "network/interfaces" = cfg.interfacesFile;
      "resolv.conf" = "/run/resolvconf/resolv.conf";
    }
    // lib.optionalAttrs config.programs.resolvconf.enable {
      "resolvconf.conf" = config.programs.resolvconf.confFile;
    };
  };
in
{
  config = lib.mkIf cfg.enable {
    providers.services.units.ifupdown-ng = {
      description = "bring up network interfaces";

      # After the logger, the firewall (not reachable before its rules load) and the device
      # manager's settle, after which interfaces are not renamed again.
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ]
      ++ config.providers.devices.lib.upTo "settled";

      type.oneshot = {
        command = pkgs.writeShellScript "ifup" ''
          ${lib.concatMapStrings (iface: ''
            # Wait for the interface's sysfs directory, bounded so a missing NIC does not stall
            # the boot.
            for _ in $(${lib.getExe' pkgs.coreutils "seq"} 1 100); do
              [ -d /sys/class/net/${iface} ] && break
              ${lib.getExe' pkgs.coreutils "sleep"} 0.1
            done
          '') cfg.auto}
          exec ${cfg.package}/bin/ifup -E ${cfg.package}/libexec/ifupdown-ng ${lib.escapeShellArgs cfg.extraArgs}
        '';
        etc = projection;
      };
    };

    providers.services.units.ifupdown-ng-down = {
      description = "bring down network interfaces";
      type.shutdown = {
        command = pkgs.writeShellScript "ifdown" ''
          ${cfg.package}/bin/ifdown -E ${cfg.package}/libexec/ifupdown-ng ${lib.escapeShellArgs cfg.extraArgs}
        '';
        etc = projection;
      };
    };
  };
}
