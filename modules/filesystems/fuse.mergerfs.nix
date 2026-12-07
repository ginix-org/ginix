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
    fileSystems = typed.variant {
      name = "mergerfs";
      description = "A mergerfs pool of `branches`, each mounted before the pool is.";
      type = lib.types.submodule {
        options = {
          branches = lib.mkOption {
            type = with lib.types; nonEmptyListOf str;
            example = [
              "/mnt/disk1"
              "/mnt/disk2"
            ];
            description = "The directories pooled, in order.";
          };
          create = typed.opt lib.types.str "The policy choosing a branch for a new file, such as `mfs` or `epmfs`.";
          minFreeSpace = typed.opt lib.types.str "Below this much free space a branch takes no new files, such as `4G`.";
        };
      };
      lower = cfg: {
        fsType = "fuse.mergerfs";
        device = lib.concatStringsSep ":" cfg.branches;
        options = typed.someOptions (
          typed.valued "category.create" cfg.create ++ typed.valued "minfreespace" cfg.minFreeSpace
        );
        depends = cfg.branches;
      };
    };

    boot.supportedFilesystems."fuse.mergerfs" = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `mergerfs` fuse filesystem.
        '';
      };
    };
  };

  config = lib.mkIf config.boot.supportedFilesystems."fuse.mergerfs".enable {
    boot.initrd.kernelModules = [
      "fuse"
    ];

    environment.systemPackages = [ pkgs.mergerfs ];
  };
}
