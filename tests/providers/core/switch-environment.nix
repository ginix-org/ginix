# a unit started by a switch has the environment it would have at boot
#
# A switch runs from whatever shell called it, usually sudo inside a login session. A unit it
# restarts must not see that shell's variables: NIX_REMOTE=daemon from a login session made a
# restarted nix-daemon connect to itself.
{
  pkgs,
  lib,
  testLib,
  backend,
  ...
}:
let
  coreLib = import ./lib.nix { inherit pkgs lib; };

  # writes its environment down, then stays up. `generation` changes the command, so the switch
  # restarts it.
  probe =
    generation:
    pkgs.writeShellScript "finix-daemon-probe-${generation}" ''
      ${coreLib.preamble}
      ${lib.getExe' pkgs.coreutils "env"} > ${coreLib.markerDir}/probe-${generation}.env
      exec ${lib.getExe' pkgs.coreutils "sleep"} infinity
    '';

  base = generation: {
    imports = [ (import ./base.nix { inherit backend coreLib; }) ];

    providers.services.units.probe = {
      type.service.command = probe generation;
      requires = [ "tmpfiles-setup" ];
    };
  };

  nextSystem = (testLib.evalNode "machine" (base "second")).config.system.topLevel;

  supported = (testLib.evalNode "machine" (base "first")).config.providers.services.switch.supported;
in
{
  name = "providers.switch-environment-${backend}";

  nodes.machine = base "first";

  testScript = ''
    ${coreLib.prelude}

    machine.start()
    wait_booted()

    machine.wait_until_succeeds("test -s ${coreLib.markerDir}/probe-first.env", timeout=60)
    machine.fail("grep -q '^STRAY_FROM_THE_SHELL=' ${coreLib.markerDir}/probe-first.env")
  ''
  + lib.optionalString supported ''

    with subtest("a switch from a shell with a stray variable"):
        machine.succeed(
            "STRAY_FROM_THE_SHELL=leaked ${nextSystem}/bin/switch-to-configuration test"
        )
        machine.wait_until_succeeds("test -s ${coreLib.markerDir}/probe-second.env", timeout=60)

    with subtest("restarts the unit without it"):
        env = machine.succeed("cat ${coreLib.markerDir}/probe-second.env")
        assert "STRAY_FROM_THE_SHELL" not in env, (
            f"the restarted unit inherited the switching shell's environment:\n{env}"
        )
  ''
  + ''

    machine.shutdown()
  '';
}
