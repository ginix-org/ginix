# A filesystem the initrd cannot mount stops the boot at the rescue shell. Leaving it carries
# on with what is mounted.
{
  lib,
  backend,
  initrd ? null,
  row ? backend,
  ...
}:
{
  name = "initrd.rescue-${row}";

  nodes.machine = {
    imports = [ (import ./machine.nix { inherit backend initrd; }) ];
    boot.initrd.emergencyAccess = true;

    # no such disk
    fileSystems."/missing" = {
      device = "/dev/vdz";
      fsType = "ext4";
      neededForBoot = true;
    };
  };

  testScript =
    { nodes }:
    let
      initrd = nodes.machine.config.providers.services.initrd;
      hosted = !nodes.machine.config.providers.services.initrd.selfHosted;
    in
    ''
      machine.start()

      with subtest("the failed wait opens the rescue shell"):
          # finit sends a task's own output to its log, so wait for the rescue's message
          machine.wait_for_console_text("wait-dev-missing failed", timeout=180)
          machine.wait_for_console_text("to continue:")

      with subtest("leaving it boots the system, without the missing filesystem"):
          if ${if hosted then "True" else "False"}:
              machine.send_console("exit\n")
          else:
              # finit's rescue shell does not switch by itself
              machine.send_console("${initrd.switchCommand}\n")
          machine.succeed("true")
          machine.fail("mountpoint -q /missing")

      machine.shutdown()
    '';
}
