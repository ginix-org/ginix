let
  programModules = builtins.mapAttrs (dir: _: ./programs/${dir}) (
    builtins.removeAttrs (builtins.readDir ./programs) [
      "README.md"

      # required modules - included by default
      "coreutils"
      "modprobe"
      "resolvconf"
      "sh"
      "shadow"

      # deprecated, remove at some point
      "openresolv"
    ]
  );

  serviceModules = builtins.mapAttrs (dir: _: ./services/${dir}) (
    builtins.removeAttrs (builtins.readDir ./services) [
      "README.md"

      # required modules - included by default
      "dbus"
      "elogind"
      "seatd"
      "sessiond"
    ]
  );

  providerModules = builtins.map (value: ./providers/${value}) (
    builtins.attrNames (builtins.removeAttrs (builtins.readDir ./providers) [ "README.md" ])
  );
in
{
  default = {
    imports = [
      ./boot
      ./environment
      ./filesystems

      # out of order on purpose: list options (environment.etc, PATH) keep merge order, so
      # moving it changes store paths
      ./init/finit

      ./fonts
      ./hardware
      ./i18n
      ./image
      ./lib
      ./misc
      ./networking
      ./nixos
      ./nixpkgs
      ./programs/coreutils
      ./programs/modprobe
      ./programs/plymouth/default-import-shim.nix
      ./programs/resolvconf
      ./programs/sh
      ./programs/shadow
      ./security
      ./services/dbus
      ./services/elogind
      ./services/seatd
      ./services/sessiond
      ./system/activation
      ./system/activation/specialisation.nix
      ./system/activation/switchable-system.nix
      ./system/nixos-compat.nix
      ./time
      ./users
      ./virtualisation/build-vm.nix
      ./xdg
    ]
    ++ providerModules;
  };
}
// programModules
// serviceModules
// {
  # alternative providers.services implementations; each is selected by its own `enable`.
  # sinit and nxinit are providers.init implementations, and bring finix-rc with them.
  dinit = ./init/dinit;
  s6-rc = ./init/s6-rc;
  runit = ./init/runit;
  nxinit = ./init/nxinit;
  sinit = ./init/sinit;
  perp = ./init/perp;
  finix-rc = ./init/finix-rc;
  openrc = ./init/openrc;
  systemd = ./init/systemd;

  # hardware

  # nixos-facter; setting `reportPath` enables it
  facter = ./hardware/facter;

  # firmware blobs, for machines without a facter report (facter imports this itself)
  firmware = ./hardware/all-firmware.nix;

  # the cpu frequency governor
  power-management = ./system/power-management.nix;

  # virtualisation

  android = ./virtualisation/android.nix;

  # a read-only erofs root for unkernel's kw layer, with the kw-init hand-off that execs
  # this system's own init; the host runner that boots the image is the caller's to build
  unkernel = ./virtualisation/unkernel.nix;
}
