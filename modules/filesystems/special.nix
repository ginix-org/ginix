{ lib, ... }:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.variant {
      name = "bind";
      description = ''
        A bind mount: the directory given, mounted again here. Sets `fsType`, `device` and the
        `bind` option.
      '';
      type = lib.types.str;
      lower = source: {
        fsType = "none";
        device = source;
        options = [ "bind" ];
      };
    };

    boot.initrd.supportedFilesystems."none" = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether to enable support for bind mounts in the initial ramdisk.
        '';
      };
    };

    boot.supportedFilesystems."none" = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether to enable support for bind mounts.
        '';
      };
    };
  };
}
