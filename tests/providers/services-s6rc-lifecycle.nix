# the s6 backend's lifecycle vocabulary: finish, timeoutKill, oneshot down, group
#
# services-s6rc.nix proves readiness and switching on this backend; this
# proves the per-unit lifecycle files only s6 has natively - `./finish`
# with its arguments, the SIGTERM-to-SIGKILL bound, a oneshot's `down`,
# and running a unit under a group that is not its user's.
{
  name = "providers.services-s6rc-lifecycle";

  nodes.machine =
    {
      pkgs,
      config,
      lib,
      ...
    }:
    let
      note = text: ''
        ${pkgs.coreutils}/bin/mkdir -p /run/svc-test
        ${pkgs.coreutils}/bin/printf '%s\n' ${text} >> /run/svc-test/order
      '';
    in
    {
      # this harness's network has no default route, and network-online
      # waits for one unboundedly - leaving the boot change holding the
      # live lock for the whole test. Nothing here needs a route.
      providers.services.units.network-online.enable = false;

      environment.systemPackages = [
        pkgs.s6
        pkgs.s6-rc
      ];

      providers.services.backend = "s6-rc";

      providers.services.units = {
        # killed below; its finish must record how it died, in the contract's
        # normalised form, before the supervisor considers it down
        fin = {
          type.service = {
            command = pkgs.writeShellScript "fin-daemon" ''
              ${note "fin"}
              exec ${pkgs.coreutils}/bin/sleep infinity
            '';
            finish = pkgs.writeShellScript "fin-cleanup" ''
              ${pkgs.coreutils}/bin/mkdir -p /run/svc-test
              ${pkgs.coreutils}/bin/printf '%s %s %s %s\n' \
                "$SERVICE_EXIT_CODE" "$SERVICE_EXIT_SIGNAL" "$SERVICE_NAME" "$1" \
                > /run/svc-test/finish.out
            '';
          };
          requires = [ "tmpfiles-setup" ];
        };

        # ignores SIGTERM: only the timeout-kill bound can put it down
        stubborn = {
          type.service = {
            command = pkgs.writeShellScript "stubborn-daemon" ''
              trap "" TERM
              ${note "stubborn"}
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

        # a oneshot which sets something up and must undo it on the way down
        setupdown = {
          type.oneshot = {
            command = pkgs.writeShellScript "setupdown-up" ''
              ${pkgs.coreutils}/bin/mkdir -p /run/svc-test
              ${pkgs.coreutils}/bin/touch /run/svc-test/setup.done
            '';
            down = pkgs.writeShellScript "setupdown-down" ''
              ${pkgs.coreutils}/bin/mkdir -p /run/svc-test
              ${pkgs.coreutils}/bin/touch /run/svc-test/setup.down
              ${pkgs.coreutils}/bin/rm -f /run/svc-test/setup.done
            '';
          };
          requires = [ "tmpfiles-setup" ];
        };
      };

      environment.etc."services-switch".source = config.system.build.servicesSwitch;
    };

  testScript = ''
    machine.start()

    with subtest("the units are up, lock free"):
        machine.wait_until_succeeds(
            "s6-rc -l /run/s6-rc -a list | grep -qx fin", timeout=120
        )
        machine.wait_until_succeeds("test -e /run/svc-test/setup.done", timeout=60)

    with subtest("finish ran on stop, with the contract's normalised facts"):
        machine.succeed("s6-rc -l /run/s6-rc -d change fin")
        machine.wait_until_succeeds("test -e /run/svc-test/finish.out", timeout=60)
        out = machine.succeed("cat /run/svc-test/finish.out").strip()
        # 256: killed by a signal. 15: SIGTERM, the supervisor's stop signal.
        # fin: SERVICE_NAME. 256 again: $1, the positional mirror.
        assert out == "256 15 fin 256", f"finish.out was {out!r}"

    with subtest("a group-only unit runs under its group"):
        machine.wait_until_succeeds("test -e /tmp/grp-gid", timeout=60)
        gid = machine.succeed("cat /tmp/grp-gid").strip()
        expected = machine.succeed("getent group nogroup | cut -d: -f3").strip()
        assert gid == expected, f"unit ran with gid {gid}, nogroup is {expected}"

    with subtest("timeoutKill puts a TERM-ignoring daemon down"):
        machine.wait_until_succeeds("pgrep -f '[s]tubborn-daemon'", timeout=60)
        machine.succeed("s6-rc -l /run/s6-rc -d change stubborn")
        machine.wait_until_fails("pgrep -f '[s]tubborn-daemon'", timeout=30)

    with subtest("a oneshot's down runs when it comes down"):
        assert machine.execute("test -e /run/svc-test/setup.down")[0] != 0
        machine.succeed("s6-rc -l /run/s6-rc -d change setupdown")
        machine.wait_until_succeeds("test -e /run/svc-test/setup.down", timeout=60)
        assert machine.execute("test -e /run/svc-test/setup.done")[0] != 0

    machine.shutdown()
  '';
}
