# Stage 1, once per initrd PID 1: finit as `self`, and finix-initrd hosting finix-rc (dinit
# has no initrd mode, so its initrd falls back to finix-rc).
#
#   nix-build tests -A initrd.luks.dinit
{
  lib,
  pkgs,
  mkTest,
  ...
}:
let
  backends = [
    "finit"
    "dinit"
  ];

  tests = {
    basic = ./basic.nix;
    etc = ./etc.nix;
    rescue = ./rescue.nix;
    luks = ./luks.nix;
    lvm = ./lvm.nix;
  };

  row =
    file:
    lib.recurseIntoAttrs (
      lib.genAttrs backends (backend: mkTest (import file { inherit pkgs lib backend; }))
    );
in
lib.mapAttrs (_: row) tests
