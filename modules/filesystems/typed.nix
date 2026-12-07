# typed filesystem entries: `fileSystems.<name>.<fsType> = { ... }`
#
# `device` is one string doing six jobs - a partition, a pseudo-filesystem's name, a bind source,
# a share, a dataset, a mapped device - and every consumer had to work out from its shape which
# one it was holding. A typed entry says so instead: the attribute is the filesystem type, and
# what it takes is what that type can be mounted from, plus the options which mean something to
# it, by name.
#
#   fileSystems."/nix".btrfs = { partition = "29ad721d-..."; subvolume = "@nix"; };
#   fileSystems."/".tmpfs = { size = "4G"; mode = "755"; };
#   fileSystems."/home/me/games".bind = "/data/games";
#
# Each filesystem module declares its own variant with the functions here - `options.fileSystems
# = typed.block { fsType = "ext4"; };` - so a module elsewhere can add one the same way. A variant lowers itself onto `device`, `fsType` and `options`, which
# stay the interface everything downstream reads - fstab, finix-init, fsck, the VM variant - so
# none of that has to know typed entries exist. The flat form still works, and the two are not
# mixed by accident: two variants on one entry both define `fsType`, which is a conflict.
#
# Block filesystems take a `partition` and nothing else. A PARTUUID is the one name for a
# partition which means the same partition on every boot; a device node is the order the disks
# were found in, and on a machine with two NVMe drives that order changes between boots.
{ lib }:
let
  # a declaration of `fileSystems` adding one optional attribute to every entry, which when set
  # defines the entry. Used as `options.fileSystems = typed.block { ... };` in a filesystem's own
  # module: declarations of an `attrsOf submodule` merge, so each module adds its own.
  variant =
    {
      name,
      type,
      description,
      lower,
    }:
    lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, ... }:
          {
            options.${name} = lib.mkOption {
              type = lib.types.nullOr type;
              default = null;
              inherit description;
            };

            config = lib.mkIf (config.${name} != null) (lower config.${name});
          }
        )
      );
    };

  # a list of mount options, or no definition at all - `options` is a non-empty list with a
  # default, and an empty definition would replace the default with nothing
  someOptions = opts: lib.mkIf (opts != [ ]) opts;

  partitionType = lib.types.strMatching "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{2}";

  partition = lib.mkOption {
    type = partitionType;
    example = "29ad721d-590e-42c4-86cb-6a21085b6795";
    description = ''
      The partition holding the filesystem, by its PARTUUID: the GPT entry's unique GUID, or
      `SSSSSSSS-PP` on an MBR disk. `lsblk -o NAME,PARTUUID,FSTYPE` lists them.

      The kernel and finix-init both resolve it by reading the partition table, so it works
      with or without an initrd, and it names the same partition on every boot.
    '';
  };

  # an optional typed mount option: `null` leaves it to the filesystem's own default
  opt =
    type: description:
    lib.mkOption {
      type = lib.types.nullOr type;
      default = null;
      inherit description;
    };

  # `name` / `noname` for a bool, nothing for null
  flag = name: v: lib.optional (v != null) (if v then name else "no${name}");

  # `name=value`, nothing for null
  valued = name: v: lib.optional (v != null) "${name}=${toString v}";

  octal = lib.types.strMatching "[0-7]{3,4}";

  # who owns the files of a filesystem with no ownership of its own (FAT, NTFS, tmpfs's root)
  ownership = {
    uid = opt lib.types.ints.unsigned "The user owning every file, by number.";
    gid = opt lib.types.ints.unsigned "The group owning every file, by number.";
  };
  permissions = {
    umask = opt octal "The permission bits cleared on every file and directory, in octal.";
    fmask = opt octal "The permission bits cleared on files, in octal.";
    dmask = opt octal "The permission bits cleared on directories, in octal.";
  };
  ownershipOptions =
    cfg:
    lib.concatMap (n: valued n (cfg.${n} or null)) [
      "uid"
      "gid"
      "umask"
      "fmask"
      "dmask"
    ];

  discard = opt lib.types.bool ''
    Whether to issue discards (TRIM) as blocks are freed. `null` is the filesystem's default;
    a periodic `fstrim` is the usual alternative.
  '';
in
{
  inherit
    variant
    partition
    partitionType
    someOptions
    opt
    flag
    valued
    octal
    ownership
    permissions
    ownershipOptions
    discard
    ;

  # a read-only image filesystem, found on a partition or in a file (which mount(8) loops)
  image =
    { fsType }:
    variant {
      name = fsType;
      description = ''
        A ${fsType} image, on a partition or in a file: set exactly one of `partition` and
        `file`.
      '';
      type = lib.types.submodule {
        options = {
          partition = opt partitionType "The partition holding the image, by its PARTUUID.";
          file = opt lib.types.str "The file holding the image, mounted through a loop device.";
        };
      };
      # the attribute names stay fixed and the check sits in a value: the module system reads a
      # definition's names before anything else, and they cannot depend on the entry itself
      lower = cfg: {
        inherit fsType;
        device =
          if (cfg.partition == null) == (cfg.file == null) then
            throw "fileSystems.<name>.${fsType}: set exactly one of `partition` and `file`"
          else if cfg.partition != null then
            "PARTUUID=${lib.toLower cfg.partition}"
          else
            cfg.file;
      };
    };

  # something with no source at all, which only needs saying: `fileSystems."/x".efivarfs = { };`
  pseudo =
    { fsType, description }:
    variant {
      name = fsType;
      inherit description;
      type = lib.types.submodule { };
      lower = _: {
        inherit fsType;
        device = fsType;
      };
    };

  # a filesystem on a partition: `partition`, plus whatever `extra` declares, which `toOptions`
  # turns into mount options
  block =
    {
      fsType,
      extra ? { },
      toOptions ? _: [ ],
    }:
    variant {
      name = fsType;
      description = ''
        A ${fsType} filesystem on a partition. Sets `fsType`, `device` and any mount options this
        type understands by name; anything else still goes in `options`.
      '';
      type = lib.types.submodule {
        options = {
          inherit partition;
        }
        // extra;
      };
      lower = cfg: {
        inherit fsType;
        device = "PARTUUID=${lib.toLower cfg.partition}";
        options = someOptions (toOptions cfg);
      };
    };

}
