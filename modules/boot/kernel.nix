{
  config,
  pkgs,
  lib,
  ...
}:
let
  inherit (lib.kernel) yes;

  # Kconfig symbols per fsType. Others can be set in `boot.kernel.structuredExtraConfig`.
  filesystemConfig = {
    "9p" = {
      NET_9P = yes;
      NET_9P_VIRTIO = yes;
      "9P_FS" = yes;
    };
    btrfs.BTRFS_FS = yes;
    # nixpkgs kernels read ext2 and ext3 with the ext4 driver rather than the standalone ones
    ext2 = {
      EXT4_FS = yes;
      EXT4_USE_FOR_EXT2 = yes;
    };
    ext4.EXT4_FS = yes;
    f2fs.F2FS_FS = yes;
    fuse.FUSE_FS = yes;
    iso9660.ISO9660_FS = yes;
    ntfs3.NTFS3_FS = yes;
    overlay.OVERLAY_FS = yes;
    squashfs = {
      SQUASHFS = yes;
      SQUASHFS_XZ = yes;
      SQUASHFS_ZSTD = yes;
    };
    tmpfs.TMPFS = yes;
    vfat = {
      FAT_FS = yes;
      VFAT_FS = yes;
      NLS_CP437 = yes;
      NLS_ISO8859_1 = yes;
    };
    xfs.XFS_FS = yes;
  };

  # The fsType the kernel mounts as root=, without an initrd. Built in even when the stock kernel
  # might have it: on x86_64, ext4, vfat and 9p are modules.
  derived =
    let
      fsType = config.boot.kernelRootFsType;
    in
    lib.optional (!config.boot.initrd.enable && fsType != null && filesystemConfig ? ${fsType}) fsType;

  # Kconfig symbols per storage driver, keyed by module name (as `lsmod` or nixos-facter give
  # them). Each includes the block layer its disks appear through.
  driverConfig = {
    ahci = {
      ATA = yes;
      SATA_AHCI = yes;
      SATA_AHCI_PLATFORM = yes;
      SCSI = yes;
      BLK_DEV_SD = yes;
    };
    mmc_block = {
      MMC = yes;
      # MMC_BLOCK cannot be built in while RPMB is a module
      RPMB = yes;
      MMC_BLOCK = yes;
      MMC_SDHCI = yes;
      MMC_SDHCI_PCI = yes;
    };
    nvme = {
      # NVME_CORE has no prompt and is `select`ed by this, so it needs no line of its own
      BLK_DEV_NVME = yes;

      # built-in NVMe forces NVME_AUTH to `y`, where nixpkgs sets `m`
      NVME_AUTH = lib.mkForce yes;
    };
    # Apple silicon NVMe, which is not PCIe. DART is its IOMMU and must probe before any module
    # loads. Not enough alone: kconfig decides NVMe before these dependencies, so they must also
    # be in the defconfig (see the Asahi host's apple-nvme-builtin.patch).
    nvme_apple = {
      NVME_APPLE = yes;
      APPLE_SART = yes;
      APPLE_DART = yes;
      APPLE_MAILBOX = yes;

      # as for `nvme`
      NVME_AUTH = lib.mkForce yes;
    };
    sd_mod = {
      SCSI = yes;
      BLK_DEV_SD = yes;
    };
    usb_storage = {
      USB_STORAGE = yes;
      SCSI = yes;
      BLK_DEV_SD = yes;
    };
    virtio_blk = {
      VIRTIO = yes;
      VIRTIO_PCI = yes;
      VIRTIO_BLK = yes;
    };
  };

  knownDrivers = lib.attrNames driverConfig;
  unknownDrivers = lib.filter (d: !(driverConfig ? ${d})) config.boot.kernel.builtinDrivers;

  # Without an initrd, every driver: a root named by uuid or label does not say what disk it is
  # on. Except seedOnly drivers, whose dependencies must be in the defconfig (a host patch) or
  # the kernel config fails.
  seedOnly = [ "nvme_apple" ];

  allDrivers = lib.optionals (!config.boot.initrd.enable) (
    lib.filter (d: !(lib.elem d seedOnly)) knownDrivers
  );

  known = lib.attrNames filesystemConfig;
  unknown = lib.filter (fs: !(filesystemConfig ? ${fs})) config.boot.kernel.builtinFilesystems;

  fromFilesystems = lib.foldl lib.recursiveUpdate { } (
    map (fs: filesystemConfig.${fs} or { }) config.boot.kernel.builtinFilesystems
  );

  fromDrivers = lib.foldl lib.recursiveUpdate { } (
    map (d: driverConfig.${d} or { }) config.boot.kernel.builtinDrivers
  );

  structuredConfig = fromFilesystems // fromDrivers // config.boot.kernel.structuredExtraConfig;
in
{
  options = {
    boot.kernel.enable =
      lib.mkEnableOption "the Linux kernel. This is useful for systemd-like containers which do not require a kernel"
      // {
        default = true;
      };

    boot.kernel.features = lib.mkOption {
      default = { };
      example = lib.literalExpression "{ debug = true; }";
      internal = true;
      description = ''
        This option allows to enable or disable certain kernel features.
        It's not API, because it's about kernel feature sets, that
        make sense for specific use cases. Mostly along with programs,
        which would have separate nixos options.
        `grep features pkgs/os-specific/linux/kernel/common-config.nix`
      '';
    };

    boot.kernelPackages = lib.mkOption {
      default = pkgs.linuxPackages;
      type = lib.types.raw;
      apply =
        kernelPackages:
        kernelPackages.extend (
          self: super: {
            kernel = super.kernel.override (originalArgs: {
              inherit (config.boot.kernel) randstructSeed;
              kernelPatches = (originalArgs.kernelPatches or [ ]) ++ config.boot.kernelPatches;
              features = lib.recursiveUpdate super.kernel.features config.boot.kernel.features;
            });
          }
        );
      # We don't want to evaluate all of linuxPackages for the manual
      # - some of it might not even evaluate correctly.
      defaultText = lib.literalExpression "pkgs.linuxPackages";
      example = lib.literalExpression "pkgs.linuxKernel.packages.linux_5_10";
      description = ''
        This option allows you to override the Linux kernel used by
        NixOS.  Since things like external kernel module packages are
        tied to the kernel you're using, it also overrides those.
        This option is a function that takes Nixpkgs as an argument
        (as a convenience), and returns an attribute set containing at
        the very least an attribute {var}`kernel`.
        Additional attributes may be needed depending on your
        configuration.  For instance, if you use the NVIDIA X driver,
        then it also needs to contain an attribute
        {var}`nvidia_x11`.

        Please note that we strictly support kernel versions that are
        maintained by the Linux developers only. More information on the
        availability of kernel versions is documented
        [in the Linux section of the manual](https://nixos.org/manual/nixos/unstable/index.html#sec-kernel-config).
      '';
    };

    boot.kernelPatches = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      example = lib.literalExpression ''
        [
          {
            name = "foo";
            patch = ./foo.patch;
            extraStructuredConfig.FOO = lib.kernel.yes;
            features.foo = true;
          }
          {
            name = "foo-ml-mbox";
            patch = (fetchurl {
              url = "https://lore.kernel.org/lkml/19700205182810.58382-1-email@domain/t.mbox.gz";
              hash = "sha256-...";
            });
          }
        ]
      '';
      description = ''
        A list of additional patches to apply to the kernel.

        Every item should be an attribute set with the following attributes:

        ```nix
        {
          name = "foo";                 # descriptive name, required

          patch = ./foo.patch;          # path or derivation that contains the patch source
                                        # (required, but can be null if only config changes
                                        # are needed)

          extraStructuredConfig = {     # attrset of extra configuration parameters without the CONFIG_ prefix
            FOO = lib.kernel.yes;       # (optional)
          };                            # values should generally be lib.kernel.yes,
                                        # lib.kernel.no or lib.kernel.module

          features = {                  # attrset of extra "features" the kernel is considered to have
            foo = true;                 # (may be checked by other NixOS modules, optional)
          };

          extraConfig = "FOO y";        # extra configuration options in string form without the CONFIG_ prefix
                                        # (optional, multiple lines allowed to specify multiple options)
                                        # (deprecated, use extraStructuredConfig instead)
        }
        ```

        There's a small set of existing kernel patches in Nixpkgs, available as `pkgs.kernelPatches`,
        that follow this format and can be used directly.
      '';
    };

    boot.kernel.randstructSeed = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "my secret seed";
      description = ''
        Provides a custom seed for the {var}`RANDSTRUCT` security
        option of the Linux kernel. Note that {var}`RANDSTRUCT` is
        only enabled in NixOS hardened kernels. Using a custom seed requires
        building the kernel and dependent packages locally, since this
        customization happens at build time.
      '';
    };

    boot.kernel.builtinFilesystems = lib.mkOption {
      type = with lib.types; listOf str;
      default = derived;
      defaultText = lib.literalMD ''
        the `fsType` of {option}`fileSystems."/"`, on a machine with no initrd - otherwise
        empty
      '';
      example = [ "btrfs" ];
      description = ''
        Filesystems to build into the kernel, by {option}`fileSystems.<name>.fsType`. Without an
        initrd, the kernel needs the root filesystem built in. Setting this replaces the default.

        For symbols not covered here, use {option}`boot.kernel.structuredExtraConfig`.
      '';
    };

    boot.kernel.builtinDrivers = lib.mkOption {
      type = with lib.types; listOf str;
      default = allDrivers;
      defaultText = lib.literalMD ''
        all of them, on a machine with no initrd - otherwise empty
      '';
      example = [
        "nvme"
        "ahci"
      ];
      description = ''
        Storage drivers to build into the kernel, by module name: `nvme`, `ahci`, `sd_mod`,
        `mmc_block`, `usb_storage`, `virtio_blk`. Without an initrd, the kernel needs the driver
        for the root disk built in. Unknown names fail an assertion.

        nixos-facter reports the same names:

        ```nix
        boot.kernel.builtinDrivers = config.facter.detected.boot.disk.kernelModules;
        ```

        Defaults to all known drivers without an initrd, since a root named by uuid or label
        does not say which disk it is on. Set to `[ ]` to build none.
      '';
    };

    boot.kernel.structuredExtraConfig = lib.mkOption {
      type = with lib.types; attrsOf raw;
      default = { };
      example = lib.literalExpression "{ BCACHEFS_FS = lib.kernel.yes; }";
      description = ''
        Kconfig symbols to set, with `lib.kernel` values (`yes`, `module`, `no`, `freeform`,
        `option`). Merged over, and overriding, the symbols from
        {option}`boot.kernel.builtinFilesystems` and {option}`boot.kernel.builtinDrivers`.

        Setting any requires building the kernel.
      '';
    };

    boot.resumeDevice = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Device from which to resume after hibernation. Empty = disabled. When set, adds resume=<device> to boot.kernelParams.";
    };

    boot.kernelParams = lib.mkOption {
      type = lib.types.listOf (
        lib.types.strMatching ''([^"[:space:]]|"[^"]*")+''
        // {
          name = "kernelParam";
          description = "string, with spaces inside double quotes";
        }
      );
      # panic=120 by default: a kernel panic on a machine nobody is watching - a server, a
      # router, a laptop closed in another room - otherwise sits at the panic prompt
      # forever, stranded. Two minutes is long enough to read a backtrace off the console
      # and short enough to come back. Dropping it takes `lib.mkForce [ ]` on the whole
      # list, which is the point: it should be a decision, not an omission.
      default = [ "panic=120" ];
      description = ''
        Parameters added to the kernel command line.

        The default is `panic=120` alone, so a panic reboots after two minutes instead of
        stranding the machine at the panic prompt; override the whole list with
        `lib.mkForce` to be rid of it.
      '';
    };

    boot.extraModulePackages = lib.mkOption {
      type = with lib.types; listOf package;
      default = [ ];
      example = lib.literalExpression "[ config.boot.kernelPackages.nvidia_x11 ]";
      description = "A list of additional packages supplying kernel modules.";
    };

    boot.kernelModules = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      apply = lib.unique;
      description = ''
        The set of kernel modules to be loaded in the second stage of
        the boot process.  Note that modules that are needed to
        mount the root file system should be added to
        {option}`boot.initrd.availableKernelModules` or
        {option}`boot.initrd.kernelModules`.
      '';
    };

    boot.initrd.availableKernelModules = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      apply = lib.unique;
      example = [
        "sata_nv"
        "ext3"
      ];
      description = ''
        The set of kernel modules in the initial ramdisk used during the
        boot process.  This set must include all modules necessary for
        mounting the root device.  That is, it should include modules
        for the physical device (e.g., SCSI drivers) and for the file
        system (e.g., ext3).  The set specified here is automatically
        closed under the module dependency relation, i.e., all
        dependencies of the modules list here are included
        automatically.  The modules listed here are available in the
        initrd, but are only loaded on demand (e.g., the ext3 module is
        loaded automatically when an ext3 filesystem is mounted, and
        modules for PCI devices are loaded when they match the PCI ID
        of a device in your system).  To force a module to be loaded,
        include it in {option}`boot.initrd.kernelModules`.
      '';
    };

    boot.initrd.kernelModules = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      apply = lib.unique;
      description = "List of modules that are always loaded by the initrd.";
    };

    system.modulesTree = lib.mkOption {
      type = with lib.types; listOf path;
      internal = true;
      default = [ ];
      description = ''
        Tree of kernel modules.  This includes the kernel, plus modules
        built outside of the kernel.  Combine these into a single tree of
        symlinks because modprobe only supports one directory.
      '';
      # Convert the list of path to only one path.
      apply =
        let
          kernel-name = config.boot.kernelPackages.kernel.name or "kernel";
        in
        modules: (pkgs.aggregateModules modules).override { name = kernel-name + "-modules"; };
    };
  };

  config = lib.mkIf config.boot.kernel.enable {
    # Passed as a kernel patch with only `structuredExtraConfig`, not `extraStructuredConfig`
    # (which nixpkgs rejects at build time; see tests/kernel-config.nix).
    boot.kernelPatches = lib.optional (structuredConfig != { }) {
      name = "finix-kernel-config";
      patch = null;
      structuredExtraConfig = structuredConfig;
    };

    warnings =
      let
        fsType = config.boot.kernelRootFsType;
      in
      lib.optional
        (
          !config.boot.initrd.enable && fsType != null && fsType != "auto" && !(filesystemConfig ? ${fsType})
        )
        ''
          The kernel is told to mount a ${fsType} filesystem as its root, which this machine has
          no initrd to mount for it, and which finix has no kernel configuration for - so nothing
          here can say whether the kernel is able to mount it at all.

          If it is not, the machine boots to a kernel panic rather than to anything which could
          report this. Build the filesystem in through boot.kernel.structuredExtraConfig, or give
          the machine an initrd.
        '';

    assertions = [
      {
        assertion = unknown == [ ];
        message = ''
          boot.kernel.builtinFilesystems names ${lib.concatStringsSep ", " unknown}, which
          finix has no kernel configuration for. Known: ${lib.concatStringsSep ", " known}.

          Set the symbols directly in boot.kernel.structuredExtraConfig instead, e.g.
          { BCACHEFS_FS = lib.kernel.yes; }.
        '';
      }

      {
        assertion = unknownDrivers == [ ];
        message = ''
          boot.kernel.builtinDrivers names ${lib.concatStringsSep ", " unknownDrivers}, which
          finix has no kernel configuration for. Known: ${lib.concatStringsSep ", " knownDrivers}.

          Set the symbols directly in boot.kernel.structuredExtraConfig instead, e.g.
          { BLK_DEV_NVME = lib.kernel.yes; }.
        '';
      }
    ];

    # use split output for modules, when available
    system.modulesTree = [
      (config.boot.kernelPackages.kernel.modules or config.boot.kernelPackages.kernel)
    ]
    ++ config.boot.extraModulePackages;

    boot.kernelModules = [
      "loop"
      "atkbd"
    ];

    boot.initrd.availableKernelModules = [
      # Note: most of these (especially the SATA/PATA modules)
      # shouldn't be included by default since nixos-generate-config
      # detects them, but I'm keeping them for now for backwards
      # compatibility.

      # Some SATA/PATA stuff.
      "ahci"
      "sata_nv"
      "sata_via"
      "sata_sis"
      "sata_uli"
      "ata_piix"
      "pata_marvell"

      # NVMe
      "nvme"

      # Standard SCSI stuff.
      "sd_mod"
      "sr_mod"

      # SD cards and internal eMMC drives.
      "mmc_block"

      # Support USB keyboards, in case the boot fails and we only have
      # a USB keyboard, or for LUKS passphrase prompt.
      "uhci_hcd"
      "ehci_hcd"
      "ehci_pci"
      "ohci_hcd"
      "ohci_pci"
      "xhci_hcd"
      "xhci_pci"
      "usbhid"
      "hid_generic"
      "hid_lenovo"
      "hid_apple"
      "hid_roccat"
      "hid_logitech_hidpp"
      "hid_logitech_dj"
      "hid_microsoft"
      "hid_cherry"
      "hid_corsair"

    ]
    ++ lib.optionals pkgs.stdenv.hostPlatform.isx86 [
      # Misc. x86 keyboard stuff.
      "pcips2"
      "atkbd"
      "i8042"

      # x86 RTC needed by the stage 2 init script.
      "rtc_cmos"
    ];

    boot.kernelParams = lib.mkIf (config.boot.resumeDevice != "") [
      "resume=${config.boot.resumeDevice}"
    ];

    boot.initrd.kernelModules = [
      # For LVM.
      "dm_mod"
    ];
  };
}
