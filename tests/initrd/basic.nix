# The initrd's units mount the system and hand over to it, run by the initrd's own service
# manager.
{
  pkgs,
  lib,
  backend,
  initrd ? null,
  row ? backend,
  ...
}:
{
  name = "initrd.basic-${row}";

  nodes.machine = {
    imports = [ (import ./machine.nix { inherit backend initrd; }) ];

    # Records the programs above it, up to PID 1, by executable: PID 1's name is `init`. The
    # switch waits for it.
    providers.services.initrd.units.ancestry = {
      description = "record what runs the initrd's units";
      type.oneshot.command = toString (
        pkgs.writeScript "ancestry" ''
          #!/bin/sh
          pid=$$
          while :; do
            basename "$(readlink /proc/$pid/exe)"
            [ "$pid" -le 1 ] && break
            # the field after the state; comm, in parentheses, may hold spaces
            pid=$(sed 's/.*) //' /proc/$pid/stat | cut -d' ' -f2)
          done > /run/initrd-ancestry
        ''
      );
    };
    providers.services.initrd.sysroot = [ "ancestry" ];
  };

  testScript =
    { nodes }:
    let
      initrd = nodes.machine.config.providers.services.initrd;

      # the program above the units, where it is not the backend's name: these leave them to
      # their supervisors
      program =
        {
          s6-rc = "s6-svscan";
          runit = "runsv";
          perp = "perpd";
        }
        .${initrd.backend} or initrd.backend;
    in
    ''
      machine.start()
      if ${if initrd.selfHosted then "False" else "True"}:
          machine.wait_for_console_text("harmonix-initrd: switching to the real system")
      machine.succeed("true")

      with subtest("${initrd.backend} ran the initrd's units, and their state moved along with /run"):
          print(machine.succeed("cat /run/initrd-ancestry"))
          machine.succeed("grep -qx ${program} /run/initrd-ancestry")

      machine.shutdown()
    '';
}
