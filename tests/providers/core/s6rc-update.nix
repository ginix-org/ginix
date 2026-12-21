# s6-rc-update must not restart a service for acquiring a new dependency
#
# This is the behaviour overlays/s6-rc-update-fixes.nix exists for, and
# it is tested by driving the patched binary directly, not through a
# switch: the switch engine restarts fingerprint-changed units itself,
# and a changed `requires` changes the fingerprint, so a switch would
# restart the dependent no matter what s6-rc-update does and could not
# tell the two apart. Invoking the update the way the backend's
# activate does - migrate the live directory onto the incoming
# database, nothing else - isolates the update's own transitions.
#
# The pipe-topology half of the overlay cannot occur in a
# harmonix-generated database (no unit declares producer-for), so it
# is not asserted here; it was verified against hand-built source
# trees while the overlay was written.
{
  pkgs,
  lib,
  testLib,
  ...
}:
let
  coreLib = import ./lib.nix { inherit pkgs lib; };

  patched = pkgs.extend (import ../../../overlays/s6-rc-update-fixes.nix);

  base = {
    imports = [
      (import ./base.nix {
        backend = "s6-rc";
        inherit coreLib;
      })
    ];

    # this harness's network has no default route, and network-online
    # waits for one unboundedly - which would leave the boot's
    # `s6-rc -up change everything` holding the live lock forever and
    # the update below unable to take it. Nothing here needs a route.
    providers.services.units.network-online.enable = false;

    providers.services.units = {
      alpha = {
        type.service.command = coreLib.daemon "alpha";
        requires = [ "tmpfiles-setup" ];
      };

      beta = {
        type.service.command = coreLib.daemon "beta";
        requires = [
          "tmpfiles-setup"
          "alpha"
        ];
      };
    };
  };

  # the same units, with beta acquiring a dependency that does not
  # exist in the first generation's database
  next = {
    imports = [ base ];

    providers.services.units = {
      beta.requires = lib.mkForce [
        "tmpfiles-setup"
        "alpha"
        "newcomer"
      ];

      newcomer = {
        type.service.command = coreLib.daemon "newcomer";
        requires = [ "tmpfiles-setup" ];
      };
    };
  };

  nextDatabase = (testLib.evalNode "machine" next).config.providers.services.s6-rc.database;
in
{
  name = "providers.s6rc-update";

  nodes.machine =
    { ... }:
    {
      imports = [ base ];

      # the patched binary is what the test drives; the backend's own
      # s6-rc is stock test pkgs, which is fine: both generations'
      # databases are the same format either way.
      environment.systemPackages = [
        patched.s6-rc
        patched.s6
      ];
    };

  testScript = ''
    ${coreLib.prelude}

    machine.start()
    # the marker waits on every enabled unit; with network-online
    # disabled above it completes, which is also what releases the
    # boot change's hold on the live lock the update needs.
    wait_booted()

    with subtest("the first generation is up"):
        machine.wait_until_succeeds("pgrep -f '[f]inix-daemon-alpha'", timeout=60)
        machine.wait_until_succeeds("pgrep -f '[f]inix-daemon-beta'", timeout=60)
        alpha_before = pid_of("alpha")
        beta_before = pid_of("beta")
        assert pid_of("newcomer") is None, "newcomer is running before the update"

    with subtest("migrating the live directory onto a database where beta gained a dependency"):
        out = machine.succeed(
            "set -o pipefail; ${patched.s6-rc}/bin/s6-rc-update -v2 -t 30000 -l /run/s6-rc ${nextDatabase}/db 2>&1 | tee /dev/console"
        )
        print(out)

    with subtest("neither service was restarted by the update"):
        # stock s6-rc-update propagates a restart to beta for acquiring
        # newcomer, and pulls newcomer up with it; the fixes keep both
        # running services exactly where they were.
        machine.sleep(2)
        assert pid_of("alpha") == alpha_before, "alpha was restarted by the update"
        assert pid_of("beta") == beta_before, (
            f"beta was restarted by the update: {beta_before} -> {pid_of('beta')}"
        )
        assert pid_of("newcomer") is None, "newcomer was started by the update itself"

    with subtest("the new dependency can still be brought up against the new database"):
        machine.succeed("s6-rc -l /run/s6-rc -u change newcomer")
        machine.wait_until_succeeds("pgrep -f '[f]inix-daemon-newcomer'", timeout=60)

    machine.shutdown()
  '';
}
