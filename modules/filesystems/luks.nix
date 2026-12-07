{
  config,
  pkgs,
  lib,
  utils,
  ...
}:
let
  typed = import ./typed.nix { inherit lib; };
in
{
  options = {
    fileSystems = typed.variant {
      name = "luks";
      description = ''
        A LUKS volume on a partition, opened in the initrd as /dev/mapper/<this entry's name>.
      '';
      type = lib.types.submodule {
        options = {
          inherit (typed) partition;
          allowDiscards = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Whether to pass discards (TRIM) through to the partition.";
          };
        };
      };
      lower = cfg: {
        fsType = "luks";
        device = "PARTUUID=${lib.toLower cfg.partition}";
        # handed to `cryptsetup open`
        options = [ "--type=luks" ] ++ lib.optional cfg.allowDiscards "--allow-discards";
      };
    };

    boot.initrd.supportedFilesystems.luks = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable LUKS encrypted device support in the initial ramdisk.
        '';
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ pkgs.cryptsetup ];
        description = ''
          Packages providing LUKS utilities in the initial ramdisk.
        '';
      };
    };

    boot.supportedFilesystems.luks = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to enable LUKS encrypted device support.
        '';
      };

      packages = lib.mkOption {
        type = with lib.types; listOf package;
        default = [ pkgs.cryptsetup ];
        description = ''
          Packages providing LUKS utilities.
        '';
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf config.boot.initrd.supportedFilesystems.luks.enable {
      boot.initrd.availableKernelModules = [
        "dm_mod"
        "dm_crypt"
        "aes"
        "blowfish"
        "twofish"
        "serpent"
        "cbc"
        "xts"
        "lrw"
        "ecb"
        "sha1"
        "sha256"
        "sha512"
        "af_alg"
        "algif_skcipher"
        "cryptd"
        "input_leds"
      ]
      ++ lib.optionals (lib.versionOlder config.boot.kernelPackages.kernel.version "7.0") [
        "aes_generic"
      ];

      boot.initrd.finit.tasks.luks =
        let
          devices = lib.filterAttrs (_: fs: fs.fsType == "luks") config.fileSystems;
        in
        lib.mkIf (devices != { }) {
          conditions = map (dev: "task/${utils.waitDevTask dev.device}/success") (lib.attrValues devices);

          tty = "@console";
          script = lib.concatMapAttrsStringSep "\n" (
            name: dev:
            let
              # cryptsetup takes a path, so a tag is resolved here, by util-linux's findfs
              source =
                if lib.hasPrefix "PARTUUID=" dev.device then
                  ''"$(${lib.getExe' pkgs.util-linux "findfs"} ${dev.device})"''
                else
                  dev.device;
            in
            "DM_DISABLE_UDEV=1 cryptsetup open ${lib.concatStringsSep " " dev.options} ${source} ${name}"
          ) devices;
        };
    })
  ];
}
