# s6-native lifecycle files: finish args, timeout-kill, oneshot down, group.
# (services-s6rc.nix covers readiness/switching on this backend.)
{
  name = "providers.services-s6rc-lifecycle";

  nodes.machine =
    {
      pkgs,
      config,
      lib,
      ...
    }:
    {
      # this harness's network has no default route, and network-online
      # waits for one unboundedly - leaving the boot change holding the
      # live lock for the whole test. Nothing here needs a route.
      providers.services.units.network-online.enable = false;

      environment.systemPackages = [
        pkgs.s6
        (pkgs.callPackage ../../pkgs/s6-rc { })
      ];

      providers.services.backend = "s6-rc";

      providers.services.units = {
        fin = {
          type.service = {
            command = pkgs.writeShellScript "fin-daemon" ''
              exec ${pkgs.coreutils}/bin/sleep infinity
            '';
            finish = pkgs.writeShellScript "fin-cleanup" ''
              ${pkgs.coreutils}/bin/printf '%s %s %s %s %s %s %s %s\n' \
                "$SERVICE_EXIT_CODE" "$SERVICE_EXIT_SIGNAL" "$SERVICE_NAME" "$1" "$3" "$4" \
                "$(${lib.getExe' pkgs.coreutils "id"} -u)" "$(${lib.getExe' pkgs.coreutils "id"} -g)" \
                > /tmp/fin.out
            '';
          };
          user = "nobody";
          group = "nogroup";
          requires = [ "tmpfiles-setup" ];
        };

        # exits voluntarily, forever: finish records each exit and exits 125
        # itself, which must not stop the supervisor restarting it
        fin-ok = {
          type.service = {
            command = pkgs.writeShellScript "fin-ok-daemon" ''
              ${pkgs.coreutils}/bin/sleep 1
              exit 3
            '';
            finish = pkgs.writeShellScript "fin-ok-cleanup" ''
              ${pkgs.coreutils}/bin/printf '%s %s %s %s\n' \
                "$SERVICE_EXIT_CODE" "$SERVICE_EXIT_SIGNAL" "$SERVICE_NAME" "$3" \
                >> /tmp/fin-ok.out
              exit 125
            '';
          };
          requires = [ "tmpfiles-setup" ];
        };

        # ignores SIGTERM: only the timeout-kill bound can put it down
        stubborn = {
          type.service = {
            command = pkgs.writeShellScript "stubborn-daemon" ''
              trap "" TERM
              while :; do ${pkgs.coreutils}/bin/sleep 1; done
            '';
            timeoutKill = 2;
          };
          requires = [ "tmpfiles-setup" ];
        };

        # group without user: primary group must be nogroup, not root's
        grp = {
          type.service.command = pkgs.writeShellScript "grp-daemon" ''
            ${lib.getExe' pkgs.coreutils "id"} -g > /tmp/grp-gid
            exec ${pkgs.coreutils}/bin/sleep infinity
          '';
          group = "nogroup";
          requires = [ "tmpfiles-setup" ];
        };

        setupdown = {
          type.oneshot = {
            command = pkgs.writeShellScript "setupdown-up" ''
              ${pkgs.coreutils}/bin/touch /tmp/setup.done
            '';
            down = pkgs.writeShellScript "setupdown-down" ''
              ${pkgs.coreutils}/bin/touch /tmp/setup.down
              ${pkgs.coreutils}/bin/rm -f /tmp/setup.done
            '';
          };
          user = "nobody";
          group = "nogroup";
          requires = [ "tmpfiles-setup" ];
        };
      };

      environment.etc."services-switch".source = config.system.build.servicesSwitch;
    };

  testScript = ''
    machine.start()

    with subtest("the units are up, lock free"):
        machine.wait_until_succeeds(
            "s6-rc -b -l /run/s6-rc -a list | grep -qx fin", timeout=120
        )
        machine.wait_until_succeeds("test -e /tmp/setup.done", timeout=60)

    with subtest("finish ran on stop, with the contract's normalised facts"):
        machine.succeed("s6-rc -b -l /run/s6-rc -d change fin")
        machine.wait_until_succeeds("test -e /tmp/fin.out", timeout=60)
        out = machine.succeed("cat /tmp/fin.out").strip()
        fields = out.split()
        # 256: killed by a signal. 15: SIGTERM, the supervisor's stop signal.
        # fin: SERVICE_NAME and $3. 256 again: $1. Then $4 (a pgid, > 0), then
        # the finish script's own uid/gid: nobody:nogroup, as configured.
        assert fields[:5] == ["256", "15", "fin", "256", "fin"], f"fin.out was {out!r}"
        assert int(fields[5]) > 0, f"$4 was not a pgid: {out!r}"
        uid = machine.succeed("getent passwd nobody | cut -d: -f3").strip()
        gid = machine.succeed("getent group nogroup | cut -d: -f3").strip()
        assert fields[6:] == [uid, gid], f"finish ran as {fields[6:]}, want [{uid}, {gid}]"

    with subtest("a voluntary exit is normalised, and finish's 125 does not stop restarts"):
        machine.wait_until_succeeds(
            "test $(wc -l < /tmp/fin-ok.out) -ge 2", timeout=60
        )
        first = machine.succeed("head -1 /tmp/fin-ok.out").strip()
        # exit code 3, no signal (SERVICE_EXIT_SIGNAL must be 0, not s6's
        # undefined $2), then the name twice over
        assert first == "3 0 fin-ok fin-ok", f"fin-ok.out first line was {first!r}"

    with subtest("a group-only unit runs under its group"):
        machine.wait_until_succeeds("test -e /tmp/grp-gid", timeout=60)
        gid = machine.succeed("cat /tmp/grp-gid").strip()
        expected = machine.succeed("getent group nogroup | cut -d: -f3").strip()
        assert gid == expected, f"unit ran with gid {gid}, nogroup is {expected}"

    with subtest("timeoutKill puts a TERM-ignoring daemon down, promptly"):
        machine.wait_until_succeeds("pgrep -f '[s]tubborn-daemon'", timeout=60)
        t0 = int(machine.succeed("date +%s"))
        machine.succeed("s6-rc -b -l /run/s6-rc -d change stubborn")
        machine.wait_until_fails("pgrep -f '[s]tubborn-daemon'", timeout=30)
        elapsed = int(machine.succeed("date +%s")) - t0
        assert 1 <= elapsed <= 20, f"stubborn took {elapsed}s to die (timeoutKill=2)"

    with subtest("a oneshot's down runs when it comes down"):
        assert machine.execute("test -e /tmp/setup.down")[0] != 0
        machine.succeed("s6-rc -b -l /run/s6-rc -d change setupdown")
        machine.wait_until_succeeds("test -e /tmp/setup.down", timeout=60)
        assert machine.execute("test -e /tmp/setup.done")[0] != 0

    machine.shutdown()
  '';
}
