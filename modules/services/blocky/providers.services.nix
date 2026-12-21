# how services.blocky runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.blocky;
in
{
  config = lib.mkIfKernel config "services.blocky" [ "linux" ] {
    providers.services.units.blocky = {
      inherit (cfg) user group;

      description = "a dns proxy and ad-blocker for the local network";

      # a route, since what it answers with comes from upstream; the logger; and the firewall
      # where there is one, since this is the machine listening
      requires = [
        "tmpfiles-setup"
        "network-online"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];

      # port 53 as a non-root user needs CAP_NET_BIND_SERVICE, granted with `setpriv`
      type.service.command = pkgs.writeShellScript "blocky" ''
        exec ${lib.getExe' pkgs.util-linux "setpriv"} \
          --ambient-caps +cap_net_bind_service \
          -- ${lib.getExe cfg.package} --config ${cfg.configFile} "$@"
      '';
    };
  };
}
