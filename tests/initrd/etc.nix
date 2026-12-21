# A projected initrd unit runs under either initrd implementation: finit as
# PID 1 itself, and finix-rc hosted by finix-initrd (the dinit row's initrd
# falls back to finix-rc; see default.nix).
#
# The probe is a service gated on its marker file,
# and a sysroot requirement, so the initrd waits until the projected /etc
# demonstrably worked: etc-exec and the projection store paths, named only
# in the unit command (finit stanzas) or the finix-rc manifest JSON, must
# both have been copied into the initramfs by contentsOf.
{
  pkgs,
  lib,
  backend,
  ...
}:
{
  name = "initrd.etc-${backend}";

  nodes.machine =
    { config, ... }:
    {
      imports = [ (import ../modules-vm/base.nix { inherit backend; }) ];

      boot.initrd.enable = true;

      providers.services.initrd = {
        sysroot = [ "etc-probe" ];

        units.etc-probe = {
          description = "prove a projected /etc in the initrd";
          requires = [ "kernel-modules" ];

          type.service = {
            etc = config.system.build.etcProjection {
              entries = [ "nsswitch.conf" ];
              links = {
                "probe.conf" = pkgs.writeText "etc-probe.conf" "projected\n";
              };
            };

            command = pkgs.writeShellScript "etc-probe" ''
              grep -q projected /etc/probe.conf
              test -e /etc/nsswitch.conf
              touch /run/etc-probe-ok
              exec sleep 3600
            '';

            readiness = [
              {
                waitFor.path.path = "/run/etc-probe-ok";
              }
            ];
          };
        };
      };
    };

  testScript =
    { nodes }:
    let
      hosted = nodes.machine.config.providers.init.initrd.backend == "finix-initrd";
    in
    assert hosted == (backend == "dinit");
    ''
      hosted = ${if hosted then "True" else "False"}

      machine.start()
      if hosted:
          machine.wait_for_console_text("finix-initrd: switching to the real system")
      # /run moves across the switch with the system, marker included
      machine.succeed("test -e /run/etc-probe-ok")

      machine.shutdown()
    '';
}
