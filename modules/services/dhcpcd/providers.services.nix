# how services.dhcpcd runs, as providers.services units
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.dhcpcd;

  # dhcpcd's hook scripts call coreutils (and resolvconf) by name, from both commands below
  hookPath = lib.makeBinPath (
    [ pkgs.coreutils ]
    ++ lib.optional config.programs.resolvconf.enable config.programs.resolvconf.package
  );
in
{
  config = lib.mkIfKernel config "services.dhcpcd" [ "linux" "freebsd" ] {
    providers.services.units.dhcpcd = {
      description = "dhcp client";

      type.service = {
        # PATH in the command, since dinit has no per-unit PATH
        command = pkgs.writeShellScript "dhcpcd" ''
          export PATH=${hookPath}
          exec ${lib.getExe cfg.package} ${lib.escapeShellArgs cfg.extraArgs}
        '';

        # dhcpcd has no readiness protocol. A second `dhcpcd -w` asks the running manager and
        # blocks until it has an address; `timeout` stops a stuck manager hanging dependants. It
        # runs the hooks too, so it needs the same PATH.
        readiness.waitFor.check.command = pkgs.writeShellScript "dhcpcd-ready" ''
          export PATH=${hookPath}

          # wait for the manager's socket: `dhcpcd -w` with no manager running becomes one
          while [ ! -S /run/dhcpcd/sock ]; do
            ${lib.getExe' pkgs.coreutils "sleep"} 0.1
          done

          exec ${lib.getExe' pkgs.coreutils "timeout"} 60 ${lib.getExe cfg.package} -w
        '';
      };

      # the firewall first, so the machine is not reachable before its ruleset loads. Units that
      # need a lease use `network-online`.
      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [
        "syslogd"
        "nftables"
      ];
    };

    providers.services.tmpfiles.rules = [
      {
        path = "/var/db/dhcpcd";
        type.directory.user = "dhcpcd";
      }
      {
        path = "/var/lib/dhcpcd";
        type.directory = {
          user = "dhcpcd";
          group = "dhcpcd";
        };
      }
    ];
  };
}
