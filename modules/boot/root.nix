# reaching the root filesystem without an initrd
#
# With `boot.initrd.enable = false` there is no stage 1: nothing loads a module, waits for a
# device or mounts anything before init runs. The kernel mounts `/` itself from what `root=`
# names on the command line, and execs `boot.init` out of it - so the work stage 1 would have
# done has to be either unnecessary or the kernel's own.
#
# That is a real configuration rather than a degraded one, and on a machine whose root is an
# ordinary partition it is the simpler of the two: an initrd exists to load the drivers needed
# to reach a root the kernel cannot reach unaided, and a kernel with those drivers built in
# needs no help. The stock `pkgs.linuxPackages` builds in ext4, virtio and 9p, among others;
# `boot.kernel.builtinFilesystems` builds in whatever else a particular root needs.
#
# What it cannot do is arrange anything: no LUKS to open, no volume group to import, no pool
# to bring online, and no second filesystem mounted before init. Everything else in
# `fileSystems` is mounted after init starts, by the contract's `mount-filesystems` unit, the
# same as on a machine which does have an initrd. The assertions below are where that line is
# drawn, because each thing on the wrong side of it fails as a machine which boots to nothing.
{
  config,
  lib,
  ...
}:
let
  root = config.fileSystems."/" or null;

  # the kernel takes these as flags of its own rather than as part of `rootflags`, and
  # `defaults` means nothing to it at all
  ownFlags = [
    "defaults"
    "ro"
    "rw"
  ];

  # and these it refuses outright, which is worse than ignoring them.
  #
  # `rootflags` is handed to the filesystem as its data string, the same as the last argument of
  # mount(2). `noatime`, `nosuid` and the rest are not data: they are bits mount(8) moves into
  # the flags word before calling mount(2), and the kernel's own root mount has no mount(8) in
  # front of it. Passed as data, the VFS rejects them with EINVAL rather than let the filesystem
  # see them, so `noatime` on the store's entry - which is on nearly every btrfs layout - made
  # the root mount fail. The rest are mount(8)'s and fstab's own, and mean nothing to a kernel.
  #
  # Dropping them costs nothing on a tmpfs root: finix-init mounts the store again at its
  # mountpoint with every option the entry asked for, flags included.
  notData =
    opt:
    lib.elem opt [
      "atime"
      "noatime"
      "diratime"
      "nodiratime"
      "relatime"
      "norelatime"
      "strictatime"
      "nostrictatime"
      "lazytime"
      "nolazytime"
      "suid"
      "nosuid"
      "dev"
      "nodev"
      "exec"
      "noexec"
      "auto"
      "noauto"
      "nofail"
      "user"
      "nouser"
      "users"
      "owner"
      "group"
      "_netdev"
    ]
    || lib.hasPrefix "x-" opt
    || lib.hasPrefix "X-" opt
    || lib.hasPrefix "comment=" opt;

  # where the store is on the filesystem the kernel mounts, which is not always /nix/store.
  #
  # `init=` is a path the kernel resolves against whatever it mounted as `/`, before anything else
  # has run. On a machine whose root is the kernel's mount that is the ordinary store path. Where
  # `/` is a tmpfs, what the kernel mounts is the filesystem holding the store - mounted as the
  # machine declared it, `subvol=` and all - and in that view the store sits wherever it sits
  # relative to its own mountpoint: `subvol=@nix` at /nix has it at /store, a filesystem mounted
  # straight at /nix/store has it at the top.
  #
  # This used to be solved the other way round, by mounting a view of the device in which the
  # store was still spelled /nix/store: the subvolume lifted by the depth of its mountpoint, so
  # `subvol=nix` at /nix became the top level. That only works when the subvolume happens to be
  # named after its mountpoint. `@nix` at /nix lifted to the top level as well, where the store is
  # at /@nix/store, and the kernel panicked with ENOENT on an `init=` nothing could resolve - and
  # which way up the top level is depends on the filesystem's default subvolume besides. Writing
  # `init=` relative to the device is correct for every layout, and needs nothing of the device
  # but that it holds the store.
  #
  # Only `init=` is spelled this way. finix-init is static and `init` is a relative symlink, so
  # nothing exec'd before the pivot names an absolute store path; `finix_system=` keeps the real
  # one, which is what it is once finix-init has mounted the store where it belongs.
  storeOnDevice =
    if virtualRoot && kernelRoot != null then
      lib.removePrefix (lib.removeSuffix "/" kernelRoot.mountPoint) builtins.storeDir
    else
      builtins.storeDir;

  # what the kernel is handed as `rootflags`: the mount's own options, less the ones the kernel
  # takes as flags of its own.
  #
  # Where the kernel mounts the final root, that mount happens exactly once and nothing remounts
  # it, so `subvol=`, `noatime` and `compress=` have to be in effect from the first instruction.
  # Where it mounts the store under a tmpfs root, it is the same mount finix-init makes again a
  # moment later, and giving the two the same options means the device is never mounted two
  # different ways at once.
  rootflags =
    if kernelRoot == null then
      [ ]
    else
      lib.filter (opt: !(lib.elem opt ownFlags) && !(notData opt)) kernelRoot.options;

  # what the kernel is handed as root=: always a PARTUUID, and nothing else is accepted.
  #
  # root= is parsed before any userspace exists, by early_lookup_bdev in block/early-lookup.c.
  # It understands a device node, a major:minor pair, PARTUUID= and PARTLABEL=; everything under
  # /dev/disk is a symlink udev or mdevd makes long after this. Of the forms it does understand,
  # only one names the partition rather than wherever the partition happens to be this boot:
  #
  #   - a device node is an enumeration order. NVMe controllers probe in parallel, so on a
  #     machine with two drives `nvme0n1` and `nvme1n1` trade places between boots. One of them
  #     did: the btrfs root was nvme1n1p2 on one boot and nvme0n1p2 on the next, where nvme1n1p2
  #     had become the other drive's 16M reserved partition, and the kernel panicked with "No
  #     filesystem could mount root" on a configuration it had booted the day before.
  #   - a major:minor pair is the same enumeration, spelled in numbers.
  #   - PARTLABEL is whatever was typed into the partitioner, and two disks set up by the same
  #     tool carry the same labels.
  #
  # PARTUUID is the partition table's own identifier for the partition, unique by construction,
  # and the kernel reads it straight out of the table. It is the one name that means the same
  # thing on every boot, so it is the one name this path takes. `/dev/disk/by-partuuid/X` is the
  # same name written as udev's symlink, and is translated.
  partuuidOf =
    d:
    if d == null then
      null
    else if lib.hasPrefix "PARTUUID=" d then
      lib.removePrefix "PARTUUID=" d
    else if lib.hasPrefix "/dev/disk/by-partuuid/" d then
      lib.removePrefix "/dev/disk/by-partuuid/" d
    else
      null;

  # other names for the same device, so that what a machine wrote down need not be the PARTUUID
  # itself - provided the group names one.
  #
  # Every group here is one device under all the names it answers to. A root written as
  # /dev/disk/by-uuid/... is resolved to the /dev/disk/by-partuuid/... beside it in the same
  # group; a group with no partuuid in it resolves nothing.
  aliasesFor =
    d:
    let
      group = lib.filter (names: lib.elem d names) config.boot.deviceAliases;
    in
    lib.unique (lib.concatLists group);

  # what the root is finally called: its own PARTUUID, or the one its aliases name.
  resolved =
    if kernelRoot == null || kernelRoot.device == null then
      null
    else
      let
        own = partuuidOf kernelRoot.device;
        aliased = lib.findFirst (u: u != null) null (map partuuidOf (aliasesFor kernelRoot.device));
        uuid = if own != null then own else aliased;
      in
      if uuid == null then null else "PARTUUID=${uuid}";

  device = resolved;

  # what the kernel is told to mount as `/`.
  #
  # Normally that is `/` itself. Where `/` is a tmpfs it cannot be: there is no device to name
  # and nothing to populate it with, so the kernel is given the filesystem holding the *store*
  # instead, and finix-init pivots to the declared tmpfs once it is running. That filesystem is
  # the one thing which must be there before anything else can be, being where the binary and
  # everything it runs live.
  kernelRoot =
    if !virtualRoot then
      root
    else
      let
        # `/` excluded, and leaving it out let an unbootable configuration through: `/` is an
        # ancestor of /nix/store like any other path, so a tmpfs root matched its own search and
        # became the thing named to the kernel. Its device is `none`, which resolves to nothing,
        # so no `root=` was emitted and the assertion below - which asks whether anything holds
        # the store - was satisfied by the root it was trying to replace.
        holders = lib.filter (fs: fs.mountPoint != "/" && lib.hasPrefix fs.mountPoint "/nix/store") (
          lib.attrValues config.fileSystems
        );
      in
      lib.foldl' (
        a: b: if a == null || lib.stringLength b.mountPoint > lib.stringLength a.mountPoint then b else a
      ) null holders;

  params = [
    "root=${device}"
  ]
  ++ lib.optional (kernelRoot.fsType != "auto") "rootfstype=${kernelRoot.fsType}"
  ++ lib.optional (rootflags != [ ]) "rootflags=${lib.concatStringsSep "," rootflags}"

  # read-write from the first instruction, unless the machine asked for otherwise.
  #
  # The usual arrangement is the opposite - the kernel mounts read-only, the init checks the
  # filesystem and remounts - and it does not survive here, because activation runs before
  # anything else this system does. On finit it is a plugin at PLUGIN_INIT, and what it writes
  # is /etc, so on a read-only root there is no /etc for finit to read its fstab out of and the
  # boot ends in sulogin. There is nothing to remount with before the thing which does the
  # remounting exists.
  ++ [ (if lib.elem "ro" kernelRoot.options then "ro" else "rw") ]

  # `rootwait`, always.
  #
  # The kernel gives up on a root that is not there yet, and whether it is there is a race it
  # cannot see the other side of: a controller's probe is asynchronous, and a driver built into
  # the kernel is not a driver that has finished binding. Without this the same machine boots or
  # does not depending on how fast its disk answered, which is the worst shape a boot failure can
  # have.
  #
  # Unconditional because there is no case for the other behaviour. Waiting costs nothing on a
  # machine whose root is already there, and the alternative is `VFS: Cannot open root device`
  # from hardware that was about to be ready.
  ++ [ "rootwait" ];

  # filesystems which have to be built before they can be mounted, which is the work a stage 1
  # exists to do. Named by fsType because that is how the contract names them: `luks` and `lvm`
  # are already fsTypes the mount generator skips for the same reason.
  assembled = lib.filter (
    fs:
    lib.elem fs.fsType [
      "luks"
      "lvm"
      "zfs"
      "mdraid"
    ]
    || lib.elem "_netdev" (fs.options or [ ])
  ) early;

  # the ones expecting an fsck that nothing on this path can perform.
  #
  # `!noCheck` alone was too broad and said so the first time it met a VM: `/persistent` there is
  # a tmpfs, which has no fsck to expect, and the assertion duly refused a configuration that was
  # fine. A filesystem only expects one if something would actually run it - so the same
  # exclusions the mount generator makes apply here, by the same reasoning and from the same list.
  neverChecked = [
    "none"
    "auto"
    "overlay"
    "bindfs"
    "iso9660"
    "udf"
    "btrfs"
    "zfs"
    "bcachefs"
    "tmpfs"
    "ramfs"
    "9p"
    "virtiofs"
    "nfs"
    "nfs4"
    "cifs"
    "vboxsf"
    "efivarfs"
    "binfmt_misc"
    "fuse.mergerfs"
  ];

  unchecked = lib.filter (fs: !fs.noCheck && !(lib.elem fs.fsType neverChecked)) early;

  # `neededForBoot` means "mounted before stage 2 init", which is a thing only an initrd can
  # do. `/` is the exception the kernel handles itself.
  # a name only udev makes, and so a name nothing has made yet on this path
  udevPath = d: d != null && lib.hasPrefix "/dev/disk/by-" d;

  # everything `mount -a` will try, which is every filesystem but the root - that one is the
  # kernel's or a stage's, and is already mounted by the time fstab is read
  fstabMounts = lib.filter (fs: fs.mountPoint != "/") (lib.attrValues config.fileSystems);

  # named by a symlink udev has not made yet
  lateNamed = lib.filter (fs: udevPath fs.device) fstabMounts;

  # named by the order the kernel found the disks in, which `mount -a` will follow wherever it
  # leads. Not a symlink and not a tag: a node such as /dev/nvme1n1p1 or /dev/sda2.
  byNode = lib.filter (
    fs:
    blockFs fs
    && fs.device != null
    && lib.hasPrefix "/dev/" fs.device
    && !(lib.hasPrefix "/dev/disk/" fs.device)
    && !(lib.hasPrefix "/dev/mapper/" fs.device)
  ) fstabMounts;

  # and the ones finix-init mounts itself, which must be named by PARTUUID for the same reason
  # root= must: anything else is an enumeration order or a label, and either can name a
  # different partition on the next boot. finix-init reads the partition tables to resolve it.
  #
  # Only block filesystems. A tmpfs, a bind mount or a network share has no partition to name.
  notBlock = [
    "none"
    "tmpfs"
    "ramfs"
    "overlay"
    "bindfs"
    "proc"
    "sysfs"
    "devtmpfs"
    "devpts"
    "mqueue"
    "cgroup2"
    "9p"
    "virtiofs"
    "nfs"
    "nfs4"
    "cifs"
    "vboxsf"
    "efivarfs"
    "binfmt_misc"
    "fuse.mergerfs"
  ];
  blockFs = fs: !(lib.elem fs.fsType notBlock) && !(lib.elem "bind" (fs.options or [ ]));
  notByPartuuid = lib.filter (
    fs: blockFs fs && !(lib.hasPrefix "PARTUUID=" (toString fs.device))
  ) early;

  early = lib.filter (fs: fs.neededForBoot && fs.mountPoint != "/") (
    lib.attrValues config.fileSystems
  );

  # a root the kernel has no way to mount from a command line: a tmpfs has no device to name,
  # and the initrd was what created one and populated it
  virtualRoot =
    root != null
    && lib.elem root.fsType [
      "tmpfs"
      "ramfs"
    ];
in
{
  # what the kernel is told to mount, by fsType, for whoever has to build a kernel that can.
  #
  # Internal: this module's own answer to "which filesystem does `root=` name", published
  # because boot/kernel.nix needs it and deriving it twice would be deriving it differently.
  # Null wherever this module emits no `root=` at all.
  options.boot.kernelRootFsType = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    internal = true;
    description = ''
      The `fsType` of the filesystem named to the kernel as `root=`, or null where nothing is.

      Normally `fileSystems."/"`. Where `/` is a tmpfs the kernel cannot mount it, so what it is
      given is the filesystem holding the store and this is that one's type.
    '';
  };

  # Internal: where `init=` finds the store on the device `root=` names. Read by the bootspec and
  # by qemu's direct kernel boot, which both write `init=`, and which have to agree with this.
  options.boot.kernelStorePath = lib.mkOption {
    type = lib.types.str;
    default = builtins.storeDir;
    internal = true;
    description = ''
      Where the store is on the filesystem the kernel mounts as `/`, and so the prefix of the
      `init=` path written to the kernel command line.

      `builtins.storeDir` unless the initrd is off and `/` is a tmpfs, in which case the kernel
      mounts the filesystem holding the store as declared, and the store is wherever it sits
      relative to that filesystem's mountpoint: /store for a filesystem at /nix, the empty
      string for one at /nix/store.
    '';
  };

  options.boot.deviceAliases = lib.mkOption {
    type = with lib.types; listOf (listOf str);
    default = [ ];
    example = [
      [
        "/dev/disk/by-uuid/430c366d-f6d8-4592-a26a-561a29d94de1"
        "/dev/disk/by-partuuid/29ad721d-590e-42c4-86cb-6a21085b6795"
      ]
    ];
    description = ''
      Groups of names which refer to the same block device.

      A machine names its root however it likes - `/dev/disk/by-uuid/...` is what a NixOS
      hardware scan writes, and what most configurations carry. With no initrd the kernel is
      handed the root as `PARTUUID=` and nothing else, so a group which includes the
      partition's `/dev/disk/by-partuuid/...` link lets the root be written any other way.

      Each element is one device under all of its names, written by hand from `lsblk -o
      NAME,PATH,PARTUUID,UUID`. A group with no partuuid in it resolves nothing - which rules
      out nixos-facter's `unix_device_names`, since those name whole disks.

      Only consulted when there is no initrd and the root is named as something the kernel
      cannot resolve. A machine with an initrd resolves its own root in stage 1, as it always
      has.
    '';
  };

  # `boot.kernel.enable` as well as the initrd being off.
  #
  # Everything here is about telling a kernel which filesystem to mount and how to find it, and a
  # configuration with no kernel has nothing to tell: a container has neither an initrd nor a
  # kernel, and would otherwise arrive at "boot.initrd.enable is false, so the kernel mounts the
  # root filesystem itself and has to be told which one" for a root nothing is going to mount.
  #
  # Which is the shape of the mistake worth naming: `!initrd.enable` reads as "the direct boot
  # path" and is not. It is every configuration that is not using an initrd, and two of those are
  # not booting at all.
  config = lib.mkIf (config.boot.kernel.enable && !config.boot.initrd.enable) {
    # `device != null` as well: with nothing resolved there is no `root=` to write, and the
    # assertions below are what should report that rather than a coercion error from this string.
    boot.kernelParams = lib.mkIf (kernelRoot != null && device != null) params;

    boot.kernelRootFsType = lib.mkIf (kernelRoot != null) kernelRoot.fsType;

    boot.kernelStorePath = storeOnDevice;

    # and never checked at boot, which the fstab has to say out loud.
    #
    # An initrd is where a root gets checked: it is the one moment the filesystem is there and
    # not yet mounted. Here the kernel mounted it read-write before userspace existed, so a
    # `pass` of 1 can only point fsck at a live filesystem, which is not a check - it is a way
    # to lose one. The check belongs somewhere this machine is not running: rescue media, or
    # the initrd this configuration is doing without.
    fileSystems."/".noCheck = lib.mkDefault true;

    # /run has to be a tmpfs before anything writes to it, and with no stage 1 nothing has
    # made it one yet.
    #
    # An initrd mounts /run as part of reaching the root, so by the time an ordinary machine
    # runs activation the tmpfs is already there. Here the first thing to touch /run is
    # activation itself, and what it writes - /run/current-system, a symlink into the store -
    # lands on the root filesystem instead. The tmpfs is then mounted over the top by the init
    # and the file is hidden rather than removed, which makes this invisible until something
    # walks the directory underneath.
    #
    # finit's bootmisc plugin is that something. It cleans stale runtime state over /tmp/,
    # /var/run/ and /var/lock/, skipping any of them which is a tmpfs - it resolves the path
    # first, so /var/run -> /run is recognised as the tmpfs it usually is and left alone. Here
    # it is not one yet, so the clean proceeds, and the walk is nftw() without FTW_PHYS: it
    # follows /run/current-system into /nix/store and removes the contents of the toplevel the
    # machine is running out of. What is left boots to a system missing its own /sw, with
    # `stty: command not found` in a shell and a different set of casualties every time.
    #
    # Mounting it here fixes that at the cause, and costs a machine which already has one
    # nothing: `mountpoint` is asked first, so on a switch - where /run is the tmpfs and is
    # holding the state of a running init - this does nothing at all.
    # /run/lock comes with it, because finit mounts the two together and would otherwise not
    # mount either: its own guard is the same question this one asks - is /run already a
    # mountpoint or a tmpfs - so a /run which is already there means finit skips the whole
    # block, the size cap on /run/lock included. That cap is what stops anything writable by
    # everyone from filling /run, and units here do write there (dbus takes /run/lock/subsys).
    # The other implementations never had it at all, so this gives it to them too.
    system.activation.scripts.runTmpfs = ''
      if ! mountpoint -q /run; then
        mkdir -p /run
        mount -t tmpfs -o mode=0755,nosuid,nodev,noexec,relatime tmpfs /run
      fi

      if ! mountpoint -q /run/lock; then
        mkdir -p /run/lock
        # sticky, unlike finit's own 0777: a directory everything can write to is one where
        # anything could otherwise remove somebody else's lock file
        mount -t tmpfs -o mode=1777,size=5m,nosuid,nodev,noexec,relatime tmpfs /run/lock
      fi
    '';

    # stage 1 would have loaded these before mounting; there is no stage 1, so they are
    # ordinary modules for the running system to load. Whatever the root itself needs is not
    # among them - that has to be built into the kernel, which is the assertion below.
    boot.kernelModules = config.boot.initrd.kernelModules;

    assertions = [
      {
        assertion = virtualRoot || root != null;
        message = ''
          boot.initrd.enable is false, so the kernel mounts the root filesystem itself and
          has to be told which one. Declare fileSystems."/".
        '';
      }

      {
        assertion = kernelRoot == null || resolved != null;
        message = ''
          boot.initrd.enable is false, so the kernel mounts ${kernelRoot.mountPoint} itself, from
          the root= on its command line - and fileSystems."${kernelRoot.mountPoint}".device is ${toString kernelRoot.device}, which is not a PARTUUID.

          With no initrd, the partition has to be named by its PARTUUID and nothing else:

            - a device node such as /dev/nvme0n1p2 is the order the disks were found in this
              boot. NVMe drives probe in parallel and trade names between boots, and the
              machine then mounts - or fails to mount - a partition on the other disk.
            - a filesystem UUID or label, or any other /dev/disk/by-* link, needs udev or
              blkid, and nothing has run either when the kernel reads root=.

          Name it by partition instead of setting device and fsType:

            fileSystems."${kernelRoot.mountPoint}".${kernelRoot.fsType}.partition = "<partuuid>";

          or write device = "PARTUUID=<uuid>". `lsblk -o NAME,PARTUUID,FSTYPE,MOUNTPOINTS`
          lists them. Or list the partuuid link among the
          device's other names in boot.deviceAliases, or set boot.initrd.enable = true.
        '';
      }

      # no assertion against a tmpfs root here any more.
      #
      # It used to say the kernel cannot mount one - true - and conclude that such a machine needs
      # an initrd, which stopped being true when finix-init learned to pivot. The kernel is given
      # the filesystem holding the store instead, and the binary puts the declared tmpfs in place
      # once it is running. What has to hold is that something *does* hold the store, which is the
      # assertion below.

      # the tmpfs root's one prerequisite
      {
        assertion = !virtualRoot || kernelRoot != null;
        message = ''
          fileSystems."/" is ${root.fsType} and boot.initrd.enable is false, so the kernel has
          nothing it can mount as a root: a tmpfs has no device to name and nothing to populate
          it with.

          What it is given instead is the filesystem holding the store, and finix-init pivots to
          the declared tmpfs once it is running - but no fileSystems entry covers /nix/store, so
          there is nothing to name and nothing for the binary to be run out of.

          Give the store a filesystem of its own, or enable the initrd so a stage builds the root.
        '';
      }

      # no assertion on how the store's filesystem is laid out any more.
      #
      # There was one, refusing any subvolume which could not be lifted to a view where the store
      # is spelled /nix/store. `init=` is now written relative to the device instead (see
      # `storeOnDevice`), so every layout which holds the store at all is one the kernel can exec
      # the init out of. It also let `@nix` at /nix through, by counting components rather than
      # comparing them, and that machine panicked at boot.

      # and it has to be mounted again once the pivot is done
      {
        assertion = !virtualRoot || kernelRoot == null || kernelRoot.neededForBoot;
        message = ''
          fileSystems."${kernelRoot.mountPoint}" holds the store and boot.initrd.enable is false,
          so the kernel mounts it to find the init - and then finix-init pivots to the declared
          tmpfs, which takes that mount with it. Nothing would put the store back.

          What the kernel mounted is scaffolding: it is there so `init=` resolves, it is detached
          once the pivot is done, and it is not mounted where the machine asked for it - it is
          `/`, not ${kernelRoot.mountPoint}. Putting it there is this entry's job, and
          finix-init makes it from the list of filesystems marked neededForBoot - which this one
          is not, so the list would not contain it and the pivot would land on an empty tmpfs with
          no store under it.

          Set fileSystems."${kernelRoot.mountPoint}".neededForBoot = true. On a machine whose
          store is its root this is implicit; on one whose root is a tmpfs it has to be said.
        '';
      }

      # `neededForBoot` is no longer refused here.
      #
      # It used to be, and the reason was sound while it held: mounting a filesystem before the
      # init runs is a thing only an initrd can do. finix-init does it now - it reads the list out
      # of finix-init.json and mounts it before activation - so what is left to refuse is not the
      # marking but the kinds of filesystem the kernel and one static binary cannot between them
      # bring into being.
      {
        assertion = assembled == [ ];
        message = ''
          boot.initrd.enable is false, so the only things that exist before the init are the root
          the kernel mounted and the mounts finix-init makes from it. ${
            lib.concatMapStringsSep ", " (fs: "${fs.mountPoint} (${fs.fsType})") assembled
          } ${
            if lib.length assembled == 1 then "needs" else "need"
          } assembling first, which is what a stage 1 is for: unlocking a volume, assembling an
          array, importing a pool, bringing up a network.

          Set boot.initrd.enable = true. finix-init mounts a filesystem; it does not construct one.
        '';
      }

      # and fsck, which cannot happen at all on this path
      {
        assertion = unchecked == [ ];
        message = ''
          boot.initrd.enable is false, so ${lib.concatMapStringsSep ", " (fs: fs.mountPoint) unchecked} ${
            if lib.length unchecked == 1 then
              "is marked neededForBoot and expects"
            else
              "are marked neededForBoot and expect"
          } to be checked, and there is no moment at which that
          could happen. An initrd is where a root gets checked, being the one point at which the
          filesystem is present and not yet mounted; here the first thing to touch it mounts it.

          Set noCheck = true to say so out loud, or enable the initrd so there is something to do
          the checking.
        '';
      }

      # the devices fstab names, which nothing has made yet
      {
        assertion = lateNamed == [ ];
        message = ''
          boot.initrd.enable is false, so ${
            lib.concatMapStringsSep ", " (fs: "${fs.mountPoint} (${toString fs.device})") lateNamed
          } ${
            if lib.length lateNamed == 1 then "is" else "are"
          } mounted by `mount -a` once the init is running - and nothing has run udev by then.
          /dev/disk/by-* is a symlink udev makes, so the mount fails exactly as a missing device
          does.

          It takes the whole boot with it, which is why this is an error and not a warning.
          `mount -a` is one task for every filesystem, so one entry failing fails all of them;
          the sysinit barrier waits on that task for ever, and a machine which never reaches
          sysinit never starts a logger - so the only record of why is on the console, if anyone
          is watching.

          mount(8) resolves these itself, through libblkid, which reads the disk rather than
          looking in /dev:

            /dev/disk/by-partuuid/X   ->  PARTUUID=X
            /dev/disk/by-partlabel/X  ->  PARTLABEL=X
            /dev/disk/by-uuid/X       ->  UUID=X
            /dev/disk/by-label/X      ->  LABEL=X

          by-id, by-path and by-diskseq have no equivalent - they describe what the hardware says
          about itself, which is udev's knowledge and not the disk's - so those have to name the
          device node instead.
        '';
      }

      # and the rest of the block devices, which `mount -a` reaches later and can resolve
      # mount(8)'s tags for - but not a node that names a different disk this boot
      {
        assertion = byNode == [ ];
        message = ''
          ${lib.concatMapStringsSep ", " (fs: "${fs.mountPoint} (${toString fs.device})") byNode} ${
            if lib.length byNode == 1 then "is" else "are"
          } named by device node, which on this machine is the order the disks were found in
          this boot. NVMe drives probe in parallel and trade names between boots, so the same
          line mounts a partition on the other disk - or fails to mount anything.

          boot.initrd.enable is false, so none of these is mounted until `mount -a` runs, and
          mount(8) resolves tags itself: name the partition with
          fileSystems."<path>".<fsType>.partition = "<partuuid>", or write device as
          PARTUUID=<uuid>, UUID=<uuid> or LABEL=<name>. `lsblk -o NAME,PARTUUID,UUID,LABEL,MOUNTPOINTS` lists them.
        '';
      }

      # and the devices finix-init mounts before the init runs
      {
        assertion = notByPartuuid == [ ];
        message = ''
          ${lib.concatMapStringsSep ", " (fs: "${fs.mountPoint} (${toString fs.device})") notByPartuuid} ${
            if lib.length notByPartuuid == 1 then "is" else "are"
          } neededForBoot and boot.initrd.enable is false, so finix-init mounts ${
            if lib.length notByPartuuid == 1 then "it" else "them"
          } before the init runs - and on this path a partition is named by PARTUUID=<uuid> and
          nothing else.

          A device node such as /dev/nvme0n1p2 names whichever partition is enumerated there
          this boot, and NVMe drives trade names between boots. A filesystem UUID or label, or
          a /dev/disk/by-* link, needs udev or blkid, which are not running yet. finix-init
          resolves a PARTUUID by reading the partition tables itself.

          Name the partition instead of setting device and fsType - ${
            lib.concatMapStringsSep ", " (
              fs: ''fileSystems."${fs.mountPoint}".${fs.fsType}.partition = "<partuuid>"''
            ) notByPartuuid
          } - or write the device as PARTUUID=<uuid>. `lsblk -o NAME,PARTUUID,FSTYPE,MOUNTPOINTS`
          lists them. If the entry does not have to exist before the init runs, drop
          neededForBoot instead, and `mount -a` resolves any of mount(8)'s forms later on.
        '';
      }
    ];
  };
}
