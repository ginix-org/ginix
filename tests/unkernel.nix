# the unkernel module, booted somewhere that is not unkernel
#
# the image it builds can only boot under unkernel's kw layer, which a QEMU machine does
# not have - so this boots the same configuration the ordinary way, with the two units
# that exec binaries out of that layer disabled, and asserts what activation got right
# before any unkernel-specific binary was involved: the generation pointer kw-init reads
# on a real boot to find the system it should exec.
{
  name = "unkernel";

  nodes.machine =
    { lib, ... }:
    {
      finit.enable = true;
      services.mdevd.enable = true;
      services.getty.enable = true;

      virtualisation.unkernel = {
        enable = true;
        distroName = "finix-test";
      };

      # QEMU is not unkernel: the machine gets the harness's ordinary boot - a kernel, an
      # initrd and the tmpfs root the store is mounted under - in place of the platform
      # defaults the module declares for the real thing
      boot.kernel.enable = lib.mkForce true;
      boot.initrd.enable = lib.mkForce true;
      fileSystems."/" = lib.mkForce {
        device = "tmpfs";
        fsType = "tmpfs";
        options = [ "mode=755" ];
      };

      providers.services.units.kwbox-tty-serve.enable = lib.mkForce false;
      providers.services.units.kw-shutdown.enable = lib.mkForce false;
    };

  testScript = ''
    machine.start()
    machine.wait_for_console_text("entering runlevel 2")

    with subtest("activation left the generation pointer for kw-init, naming the running system"):
        machine.succeed('test "$(readlink -f /etc/finix-system)" = "$(readlink -f /run/current-system)"')
        machine.succeed("test -x /etc/finix-system/init")

    machine.shutdown()
  '';
}
