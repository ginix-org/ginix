# how services.dnsmasq runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.dnsmasq;

  interfaces = lib.filter lib.isString (
    lib.optionals (cfg.settings ? interface) (lib.toList cfg.settings.interface)
  );
in
{
  config = lib.mkIfKernel config "services.dnsmasq" [ "linux" ] {
    providers.services.units.dnsmasq = {
      description = "dnsmasq dns and dhcp server";

      # whatever configures the interfaces it serves; the logger; the firewall, if any
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "ifupdown-ng"
        "network-manager"
        "iwd"
        "syslogd"
        "nftables"
      ];

      type.service = {
        # Started as root: dnsmasq drops to `user` and `group` itself, keeping the capabilities
        # DHCP needs. It first waits for each named interface to be up, as `bind-interfaces`
        # needs them.
        command = pkgs.writeShellScript "dnsmasq" ''
          for interface in ${lib.escapeShellArgs interfaces}; do
            until [ -e "/sys/class/net/$interface/flags" ] &&
              [ $(( $(${lib.getExe' pkgs.coreutils "cat"} "/sys/class/net/$interface/flags") & 1 )) -eq 1 ]; do
              ${lib.getExe' pkgs.coreutils "sleep"} 0.1
            done
          done

          exec ${lib.getExe' cfg.package "dnsmasq"} --keep-in-foreground \
            --user=${cfg.user} --group=${cfg.group} \
            --conf-file=${config.environment.etc."dnsmasq.conf".source}
        '';

        # re-reads /etc/hosts on SIGHUP
        reloadTriggers = [ config.environment.etc.hosts.source ];
        reload = "${lib.getExe' pkgs.procps "pkill"} -HUP -x dnsmasq";
      };
    };

    # the lease file's directory
    providers.services.tmpfiles.rules = [
      {
        path = "/var/lib/dnsmasq";
        type.directory = {
          mode = "0750";
          inherit (cfg) user group;
        };
      }
    ];
  };
}
