{
  config,
  lib,
  ...
}:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.variant {
      name = "9p";
      description = ''
        A 9p share - from a hypervisor, as qemu's virtfs - by the tag it is exported under.
      '';
      type = lib.types.submodule {
        options = {
          tag = lib.mkOption {
            type = lib.types.str;
            description = "The tag the share is exported under.";
          };
          trans = typed.opt lib.types.str "The transport, such as `virtio`.";
          version = typed.opt (lib.types.enum [
            "9p2000"
            "9p2000.u"
            "9p2000.L"
          ]) "The protocol version.";
          msize = typed.opt lib.types.ints.positive "The most bytes in one message.";
          cache = typed.opt (lib.types.enum [
            "none"
            "loose"
            "fscache"
            "mmap"
            "readahead"
          ]) "The caching mode.";
        };
      };
      lower = cfg: {
        fsType = "9p";
        device = cfg.tag;
        options = typed.someOptions (
          typed.valued "trans" cfg.trans
          ++ typed.valued "version" cfg.version
          ++ typed.valued "msize" cfg.msize
          ++ typed.valued "cache" cfg.cache
        );
      };
    };

    boot.initrd.supportedFilesystems."9p" = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `9p` filesystem in the initial ramdisk.
        '';
      };
    };

    boot.supportedFilesystems."9p" = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable support for the `9p` filesystem.
        '';
      };
    };
  };

  config =
    let
      modsIf = v: lib.mkIf v [ "9p" ];
    in
    {
      boot.kernelModules = modsIf config.boot.supportedFilesystems."9p".enable;
      boot.initrd.kernelModules = modsIf config.boot.initrd.supportedFilesystems."9p".enable;
    };
}
