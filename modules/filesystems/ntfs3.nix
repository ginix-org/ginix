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
      fsType = "ntfs3";
      extra = typed.ownership // typed.permissions // { inherit (typed) discard; };
      toOptions = cfg: typed.ownershipOptions cfg ++ typed.flag "discard" cfg.discard;
    };

    boot.initrd.supportedFilesystems.ntfs3 = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ ];
      };
    };

    boot.supportedFilesystems.ntfs3 = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ ];
      };
    };
  };

  config = lib.mkIf config.boot.supportedFilesystems.ntfs3.enable {
    boot.initrd.availableKernelModules = lib.mkIf config.boot.initrd.supportedFilesystems.ntfs3.enable [
      "ntfs3"
    ];

    boot.supportedFilesystems.ntfs3.packages = [ pkgs.ntfsprogs-plus ];
  };
}
