{ lib, ... }:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.pseudo {
      fsType = "efivarfs";
      description = "The EFI variables, conventionally at /sys/firmware/efi/efivars.";
    };

    boot.supportedFilesystems.efivarfs = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `efivarfs` filesystem.
        '';
      };
    };
  };
}
