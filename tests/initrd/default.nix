# Stage 1, once per initrd service manager. A row runs its manager in the initrd and on the
# system; `<initrd>-under-<system>` runs one in the initrd and another on the system.
#
#   nix-build tests -A initrd.luks.dinit
{
  lib,
  pkgs,
  mkTest,
  ...
}:
let
  rows = [
    "finit"
    "dinit"
    "dinit-under-s6-rc"
    "harmonix-rc-under-dinit"
    "s6-rc"
    "runit"
    "perp-under-sinit"
    "openrc"
  ];

  tests = {
    basic = ./basic.nix;
    rescue = ./rescue.nix;
    luks = ./luks.nix;
    lvm = ./lvm.nix;
  };

  argsOf =
    row:
    let
      parts = lib.splitString "-under-" row;
    in
    if lib.length parts == 2 then
      {
        initrd = lib.head parts;
        backend = lib.last parts;
      }
    else
      { backend = row; };

  testsOf =
    file:
    lib.recurseIntoAttrs (
      lib.genAttrs rows (row: mkTest (import file ({ inherit pkgs lib row; } // argsOf row)))
    );
in
lib.mapAttrs (_: testsOf) tests
