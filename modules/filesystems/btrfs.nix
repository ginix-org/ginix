{
  config,
  pkgs,
  lib,
  ...
}:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.block {
      fsType = "btrfs";
      extra.subvolume = lib.mkOption {
        type = with lib.types; nullOr str;
        default = null;
        example = "@nix";
        description = ''
          The subvolume to mount, by its path from the top of the filesystem. `null` mounts the
          filesystem's default subvolume.
        '';
      };
      extra.compress = typed.opt (lib.types.strMatching "(zlib|lzo|zstd)(:[0-9]+)?|no") ''
        Transparent compression for newly written data: an algorithm, and for zlib and zstd an
        optional level, as `zstd:1`. `no` turns it off.
      '';
      extra.compressForce = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Compress every write, rather than giving up on a file whose start does not compress.
        '';
      };
      extra.discard = typed.opt (lib.types.enum [
        "async"
        "sync"
        "off"
      ]) "How freed blocks are discarded. `null` is btrfs's default, `async` on SSDs since 6.2.";
      extra.autodefrag = typed.opt lib.types.bool "Whether to defragment files written randomly in small pieces.";
      extra.ssd = typed.opt lib.types.bool "Whether to use SSD allocation. `null` lets btrfs decide from the device.";
      toOptions =
        cfg:
        typed.valued "subvol" cfg.subvolume
        ++ typed.valued (if cfg.compressForce then "compress-force" else "compress") cfg.compress
        ++ lib.optional (cfg.discard != null) (
          if cfg.discard == "off" then "nodiscard" else "discard=${cfg.discard}"
        )
        ++ typed.flag "autodefrag" cfg.autodefrag
        ++ typed.flag "ssd" cfg.ssd;
    };

    boot.initrd.supportedFilesystems.btrfs = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `btrfs` filesystem in the initial ramdisk.
        '';
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ pkgs.btrfs-progs ];
        description = ''
          Packages providing filesystem utilities for `btrfs` in the initial ramdisk.
        '';
      };
    };

    boot.supportedFilesystems.btrfs = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `btrfs` filesystem.
        '';
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ pkgs.btrfs-progs ];
        description = ''
          Packages providing filesystem utilities for `btrfs`.
        '';
      };
    };
  };

  config = lib.mkIf config.boot.initrd.supportedFilesystems.btrfs.enable {
    boot.initrd.kernelModules = [ "btrfs" ];
    boot.initrd.availableKernelModules = [
      "crc32c"
    ]
    ++ lib.optionals (config.boot.kernelPackages.kernel.kernelAtLeast "5.5") [
      # The canonical names of these modules are not very stable, so use the algorithm names that the btrfs module expects.
      # See: https://github.com/torvalds/linux/blob/v6.19-rc1/fs/btrfs/super.c#L2705-L2708
      "xxhash64"
      "sha256" # Should be baked into our kernel, just to be sure
      "blake2b-256"
    ];
  };
}
