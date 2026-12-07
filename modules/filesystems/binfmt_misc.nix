{ lib, ... }:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.pseudo {
      fsType = "binfmt_misc";
      description = "The kernel's binary format registry, conventionally at /proc/sys/fs/binfmt_misc.";
    };

    boot.supportedFilesystems.binfmt_misc = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `binfmt_misc` filesystem.

          Not storage: it is the kernel's interface for registering a binary format against an
          interpreter, and mounting it is how those registrations become writable. See
          {option}`boot.binfmt.registrations`.
        '';
      };
    };
  };
}
