# The machine an initrd test boots: the module tests' machine, with `initrd` as the initrd's
# service manager when set.
{
  backend,
  initrd ? null,
}:
{
  lib,
  modules,
  ...
}:
{
  imports = [
    (import ../modules-vm/base.nix { inherit backend; })
  ]
  # finit is in the default module set
  ++ lib.optional (initrd != null && initrd != "finit" && initrd != backend) modules.${initrd};

  boot.initrd.enable = true;
  providers.services.initrd.backend = lib.mkIf (initrd != null) initrd;
}
