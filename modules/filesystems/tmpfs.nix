{ lib, ... }:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.variant {
      name = "tmpfs";
      description = ''
        A tmpfs: memory-backed, empty at every boot. Sets `fsType` and `device`, and the options
        below by name; anything else still goes in `options`.
      '';
      type = lib.types.submodule {
        options = {
          size = lib.mkOption {
            type = with lib.types; nullOr str;
            default = null;
            example = "4G";
            description = "The most it may hold, as tmpfs takes it: bytes with an optional k, m or g, or a percentage of RAM. `null` is tmpfs's own default, half of RAM.";
          };
          mode = lib.mkOption {
            type = with lib.types; nullOr str;
            default = null;
            example = "755";
            description = "The permissions of its root directory, in octal.";
          };
        };
      };
      lower = cfg: {
        fsType = "tmpfs";
        device = "tmpfs";
        options = typed.someOptions (
          lib.optional (cfg.size != null) "size=${cfg.size}"
          ++ lib.optional (cfg.mode != null) "mode=${cfg.mode}"
        );
      };
    };

    boot.initrd.supportedFilesystems.tmpfs = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether to enable support for the `tmpfs` filesystem in the initial ramdisk.
        '';
      };
    };

    boot.supportedFilesystems.tmpfs = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether to enable support for the `tmpfs` filesystem.
        '';
      };
    };
  };
}
