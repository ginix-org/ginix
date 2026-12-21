# units log to syslog through sissylog, tagged with their names
#
# And, without a machine, the user scope: on a machine whose units use s6-log, a user named in
# services.sissylog.users logs with sissylog and everyone else follows the system.
{
  pkgs,
  lib,
  testLib,
  backend,
  ...
}:
let
  coreLib = import ../providers/core/lib.nix { inherit pkgs lib; };

  mixed =
    (testLib.evalNode "machine" {
      imports = [ (import ./base.nix { inherit backend; }) ];

      services.sysklogd.enable = true;
      services.s6-log.enable = true;
      services.sissylog.users = [ "bob" ];

      users.users = lib.genAttrs [ "alice" "bob" ] (_: {
        isNormalUser = true;
      });

      providers.services.users = lib.genAttrs [ "alice" "bob" ] (_: { });
    }).config;

  loggerOf = user: baseNameOf (lib.head mixed.providers.services.users.${user}.log.command);
in
# alice follows the system's s6-log, as herself; bob is sent to syslog
assert lib.hasSuffix "-s6-log-alice" (loggerOf "alice");
assert loggerOf "bob" == "sissylog";
{
  name = "modules.sissylog-${backend}";

  nodes.machine =
    { config, ... }:
    {
      imports = [ (import ./base.nix { inherit backend; }) ];

      services.sysklogd.enable = true;
      services.sysklogd.extraConfig = "*.* /var/log/units";
      services.sissylog.enable = true;

      providers.services.units = {
        talker = {
          type.service.command = pkgs.writeShellScript "talker" ''
            echo talker-says-hello
            exec ${lib.getExe' pkgs.coreutils "sleep"} infinity
          '';
          requires = [ "syslogd" ];
        };

        booted = coreLib.bootedUnit config.providers.services.units;
      };

      providers.services.tmpfiles.rules = [
        {
          path = coreLib.markerDir;
          type.directory.mode = "1777";
        }
      ];
    };

  testScript = ''
    machine.start()
    machine.wait_until_succeeds("test -e ${coreLib.bootedMarker}", timeout=300)

    with subtest("a unit's output reaches syslog, tagged with its name"):
        machine.wait_until_succeeds(
            "grep -q 'talker.*talker-says-hello' /var/log/units", timeout=60
        )

    with subtest("syslogd runs with its own /etc projection"):
        # config and extraConfig are read from its projection
        machine.succeed(
            "pid=$(pgrep -x syslogd | head -n 1); test -n $pid"
            " && test -e /proc/$pid/root/etc/syslog.conf"
            " && grep -q '/var/log/units' /proc/$pid/root/etc/syslog.d/nixos.conf"
            " && test $(readlink /proc/$pid/ns/mnt) != $(readlink /proc/1/ns/mnt)"
        )

    machine.shutdown()
  '';
}
