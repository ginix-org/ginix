{ lib, ... }:
let
  specialFSTypes = [
    "proc"
    "sysfs"
    "tmpfs"
    "ramfs"
    "devtmpfs"
    "devpts"
  ];

  # Check whenever fileSystem is needed for boot.  NOTE: Make sure
  # pathsNeededForBoot is closed under the parent relationship, i.e. if /a/b/c
  # is in the list, put /a and /a/b in as well.
  pathsNeededForBoot = [
    "/"
    "/etc"
    "/nix"
    "/nix/store"
    "/usr"
    "/var"
    "/var/lib"
    "/var/log"
  ];

  addCheckDesc =
    desc: elemType: check:
    lib.types.addCheck elemType check
    // {
      description = "${elemType.description} (with check: ${desc})";
    };

  nonEmptyWithoutTrailingSlash = addCheckDesc "non-empty without trailing slash" lib.types.str (
    s: (builtins.match "[ \t\n]*" s) == null && (builtins.match ".+/" s) == null
  );

  fileSystemOpts =
    { name, config, ... }:
    {
      options = {
        mountPoint = lib.mkOption {
          example = "/mnt/usb";
          type = nonEmptyWithoutTrailingSlash;
          description = "Location of the mounted file system.";
        };

        device = lib.mkOption {
          default = null;
          example = "/dev/sda";
          type = with lib.types; nullOr nonEmptyStr;
          description = "Location of the device.";
        };

        fsType = lib.mkOption {
          default = "auto";
          example = "ext3";
          type = lib.types.nonEmptyStr;
          description = "Type of the file system.";
        };

        label = lib.mkOption {
          default = null;
          example = "root-partition";
          type = with lib.types; nullOr nonEmptyStr;
          description = "Label of the device (if any).";
        };

        noCheck = lib.mkOption {
          default = false;
          type = lib.types.bool;
          description = "Disable running fsck on this filesystem.";
        };

        options = lib.mkOption {
          default = [ "defaults" ];
          example = [ "data=journal" ];
          description = "Options used to mount the file system.";
          type = with lib.types; nonEmptyListOf nonEmptyStr;
        };

        depends = lib.mkOption {
          default = [ ];
          example = [ "/persist" ];
          type = lib.types.listOf nonEmptyWithoutTrailingSlash;
          description = ''
            List of paths that should be mounted before this one. This filesystem's
            {option}`device` and {option}`mountPoint` are always
            checked and do not need to be included explicitly. If a path is added
            to this list, any other filesystem whose mount point is a parent of
            the path will be mounted before this filesystem. The paths do not need
            to actually be the {option}`mountPoint` of some other filesystem.
          '';
        };

        # mount(8)'s own flags, the ones every filesystem takes. Each is `null` or false by
        # default, which adds nothing: the entry mounts with whatever the filesystem defaults to.
        readOnly = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Whether to mount the filesystem read-only (`ro`).";
        };

        atime = lib.mkOption {
          type =
            with lib.types;
            nullOr (enum [
              "noatime"
              "relatime"
              "strictatime"
            ]);
          default = null;
          example = "noatime";
          description = ''
            When reading a file updates its access time: never, only when it is older than the
            last write (`relatime`, the kernel's default), or on every read. `null` adds nothing.
          '';
        };

        lazytime = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Whether to keep timestamp updates in memory until something else writes the inode.";
        };

        noSuid = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Whether to ignore setuid and setgid bits on this filesystem (`nosuid`).";
        };

        noDev = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Whether to refuse device nodes on this filesystem (`nodev`).";
        };

        noExec = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Whether to refuse running programs from this filesystem (`noexec`).";
        };

        noFail = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Whether a failure to mount this filesystem is not an error (`nofail`).";
        };

        noAuto = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Whether to leave this filesystem unmounted until asked (`noauto`).";
        };

        neededForBoot = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Whether this filesystem is needed for boot. If set, the filesystem
            will be mounted in the initial ramdisk.
          '';
        };
      };

      config = {
        mountPoint = lib.mkDefault name;
        device = lib.mkIf (lib.elem config.fsType specialFSTypes) (lib.mkDefault config.fsType);
        neededForBoot = lib.mkIf (lib.elem config.mountPoint pathsNeededForBoot) (lib.mkForce true);

        # merged with `options` and whatever a typed entry adds, rather than replacing either
        options =
          let
            flags =
              lib.optional config.readOnly "ro"
              ++ lib.optional (config.atime != null) config.atime
              ++ lib.optional config.lazytime "lazytime"
              ++ lib.optional config.noSuid "nosuid"
              ++ lib.optional config.noDev "nodev"
              ++ lib.optional config.noExec "noexec"
              ++ lib.optional config.noFail "nofail"
              ++ lib.optional config.noAuto "noauto";
          in
          lib.mkIf (flags != [ ]) flags;
      };
    };

  swapDeviceOpts = _: {
    options = {
      device = lib.mkOption {
        example = "/dev/sda2";
        type = lib.types.nonEmptyStr;
        description = "Path of the swap device or file.";
      };

      label = lib.mkOption {
        default = null;
        example = "swap";
        type = with lib.types; nullOr nonEmptyStr;
        description = "Label of the swap device (if any).";
      };

      priority = lib.mkOption {
        default = null;
        example = 100;
        type = with lib.types; nullOr int;
        description = ''
          Specify the priority of the swap device. Higher numbers
          indicate higher priority. `null` lets the kernel choose
          a priority, starting at -1 and going down.
        '';
      };

      options = lib.mkOption {
        default = [ "defaults" ];
        example = [ "nofail" ];
        type = with lib.types; nonEmptyListOf nonEmptyStr;
        description = "Options used to set up the swap device.";
      };

      discardPolicy = lib.mkOption {
        default = null;
        example = "both";
        type =
          with lib.types;
          nullOr (enum [
            "once"
            "pages"
            "both"
          ]);
        description = ''
          Specify the discard policy for the swap device. If "once",
          then the discard operation will be performed once, at swapon
          invocation. If "pages", then the discard operation will be
          performed on every freed page (this is "discard" semantics
          in swap parlance, not TRIM). If "both", then both will be
          enabled. If unset, then no discard policy is applied.
        '';
      };

      randomEncryption = {
        enable = lib.mkOption {
          default = false;
          type = lib.types.bool;
          description = ''
            Encrypt swap device with a random key. This way you won't have a
            persistent swap device, the entire contents become unreadable
            after every reboot. Mutually exclusive with {option}`label`,
            since the underlying mapped device is regenerated on every boot
            and is therefore not activated through `/etc/fstab` like a
            regular swap device, but through a dedicated `finit` task.
          '';
        };

        cipher = lib.mkOption {
          default = "aes-xts-plain64";
          type = lib.types.nonEmptyStr;
          description = ''
            Specify the cipher to use, see {command}`cryptsetup
            benchmark` for a list of options.
          '';
        };

        keySize = lib.mkOption {
          default = 256;
          type = lib.types.ints.positive;
          description = "Specify the size of the randomly generated key, in bits.";
        };

        sectorSize = lib.mkOption {
          default = 0;
          type = lib.types.ints.unsigned;
          description = ''
            Specify the sector size in bytes, or `0` to let
            {command}`cryptsetup` pick the default.
          '';
        };

        source = lib.mkOption {
          default = "/dev/urandom";
          type = lib.types.nonEmptyStr;
          description = ''
            Source of randomness used to generate the swap
            encryption key on every boot.
          '';
        };

        allowDiscards = lib.mkOption {
          default = false;
          type = lib.types.bool;
          description = ''
            Whether to allow TRIM requests to the underlying device.
            This option has security implications, see the
            upstream NixOS manual section on swap encryption.
          '';
        };
      };
    };
  };
in
{
  options = {
    fileSystems = lib.mkOption {
      type = with lib.types; attrsOf (submodule fileSystemOpts);
      default = { };
      example = lib.literalExpression ''
        {
          "/".tmpfs = { size = "4G"; mode = "755"; };
          "/nix" = {
            btrfs = {
              partition = "29ad721d-590e-42c4-86cb-6a21085b6795";
              subvolume = "@nix";
            };
            options = [ "compress=zstd" "noatime" ];
          };
          "/boot".vfat.partition = "3fbd90bc-2f3d-4556-bcdc-4b73ef801fa7";
          "/home/me/games".bind = "/data/games";
          "/data" = {
            device = "/dev/disk/by-label/data";
            fsType = "ext4";
          };
        }
      '';
      description = ''
        The file systems to be mounted. It must include an entry for the root directory.

        An entry is best written by its type: `fileSystems."/nix".btrfs = { ... }` takes the
        partition the filesystem lives on, by PARTUUID, and the options that type understands
        by name (`subvolume`, `size`, ...). Each filesystem module adds its own; see
        `fileSystems.<name>.<fsType>`. Further mount options still go in `options`.

        The flat form - `device`, `fsType` (defaults to `"auto"`) and `options` (defaults to
        `[ "defaults" ]`) - works too, and is what a typed entry is lowered to. Setting two
        types on one entry is a conflict on `fsType`.
      '';
    };

    swapDevices = lib.mkOption {
      type = with lib.types; listOf (submodule swapDeviceOpts);
      default = [ ];
      example = [
        { device = "/dev/sda2"; }
      ];
      description = ''
        The swap devices and swap files. These are activated at boot time.
      '';
    };
  };
}
