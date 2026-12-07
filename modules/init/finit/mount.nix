{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  cfg = config.boot.initrd;

  isBind = fs: lib.elem "bind" fs.options;
  isZfs = fs: fs.fsType == "zfs";
  isSpecial =
    fs:
    lib.elem fs.fsType [
      "proc"
      "sysfs"
      "tmpfs"
      "ramfs"
      "devtmpfs"
      "devpts"
    ];
  isPseudo =
    fs:
    lib.elem fs.fsType [
      "luks"
      "lvm"
    ];

  # `PARTUUID=` - what a typed entry is written as, and the one form the direct path accepts - is
  # a tag, not a path: `[ -e ]` on it is false for ever, so it is waited for by asking util-linux's
  # findfs, which reads the partition tables through libblkid and needs no /dev/disk link. By its
  # store path, because busybox's findfs comes first on the initrd's PATH and knows no PARTUUID.
  # mount(8) is util-linux's here too, and resolves the tag itself.
  isTag = fs: fs.device != null && lib.hasPrefix "PARTUUID=" fs.device;
  findfs = lib.getExe' pkgs.util-linux "findfs";

  needsWaitDev =
    fs:
    !(isBind fs)
    && !(isSpecial fs)
    && !(isZfs fs)
    && fs.device != null
    && (lib.hasPrefix "/" fs.device || isTag fs);

  poolOf = fs: lib.head (lib.splitString "/" fs.device);

  # "/nix" precedes "/nix/store" but not "/nixos"; "/" precedes everything
  pathIsPrefix = a: b: a == b || a == "/" || lib.hasPrefix (a + "/") b;

  mountable = lib.filter (fs: fs.neededForBoot && !(isPseudo fs)) (lib.attrValues config.fileSystems);

  # a bind mount's source must be mounted before the bind itself
  parentPaths = fs: fs.depends ++ lib.optional (isBind fs) fs.device;

  parentConditions =
    fs:
    let
      isParent =
        p:
        p.mountPoint != fs.mountPoint
        && (
          pathIsPrefix p.mountPoint fs.mountPoint || lib.any (pathIsPrefix p.mountPoint) (parentPaths fs)
        );
    in
    map (p: "task/mount-${utils.escapePath p.mountPoint}/success") (lib.filter isParent mountable);

  readinessConditions =
    fs:
    if isZfs fs then
      [ "task/zpool-import-${utils.escapePath (poolOf fs)}/success" ]
    else if needsWaitDev fs then
      [ "task/${utils.waitDevTask fs.mountPoint}/success" ]
    else
      [ ];

  deviceConditions =
    lib.optionals config.services.mdevd.enable [ "run/coldplug/success" ]
    ++ lib.optionals config.services.gardendevd.enable [ "run/gardendevctl:2/success" ]
    ++ lib.optionals config.services.udev.enable [ "run/udevadm:5/success" ]
    ++ lib.optionals config.services.keventd.enable [ "service/keventd/ready" ];

  names = map (fs: utils.escapePath fs.mountPoint) mountable;

  waitDevs = lib.filter (fs: needsWaitDev fs && (fs.neededForBoot || isPseudo fs)) (
    lib.attrValues config.fileSystems
  );
  waitDevName = fs: utils.waitDevTask (if isPseudo fs then fs.device else fs.mountPoint);
in
{
  config = {
    boot.initrd.finit.tasks = lib.mkMerge [
      (lib.genAttrs' waitDevs (
        fs:
        lib.nameValuePair (waitDevName fs) {
          conditions = deviceConditions;
          script = ''
            # 90s total timeout, polled every 0.1s (busybox sleep supports fractional)
            tries=900
            i=0
            while [ "$i" -lt "$tries" ]; do
              if ${
                if isTag fs then ''${findfs} "${fs.device}" >/dev/null 2>&1'' else ''[ -e "${fs.device}" ]''
              }; then
                exit 0
              fi
              i=$((i + 1))
              sleep 0.1
            done

            printf 'finix-wait-dev: %s did not appear after 90s\n' "${fs.device}" >&2
            exit 1
          '';
        }
      ))
      (lib.genAttrs' mountable (
        fs:
        lib.nameValuePair "mount-${utils.escapePath fs.mountPoint}" {
          conditions = readinessConditions fs ++ parentConditions fs;
          command =
            let
              targetRoot = "/sysroot";

              # an overlay names its layers as directories, and the kernel resolves them when
              # the mount happens - which here is in the initrd, where the real root is still
              # under /sysroot. Left as written they resolve against the initrd's own root and
              # the mount fails with "overlayfs: failed to resolve '...': -2". The mount keeps
              # working across switch_root, because what it holds is the directories rather
              # than the paths they were named by.
              rebase =
                opt:
                let
                  parts = lib.splitString "=" opt;
                  key = lib.head parts;
                  value = lib.concatStringsSep "=" (lib.tail parts);
                in
                if
                  fs.fsType == "overlay"
                  && lib.elem key [
                    "lowerdir"
                    "upperdir"
                    "workdir"
                  ]
                then
                  # lowerdir takes a colon-separated list
                  "${key}=${lib.concatMapStringsSep ":" (dir: "${targetRoot}${dir}") (lib.splitString ":" value)}"
                else
                  opt;

              opts = lib.concatStringsSep "," (map rebase fs.options ++ [ "X-mount.mkdir" ]);
            in
            if isBind fs then
              "mount -o ${opts} ${targetRoot}${fs.device} ${targetRoot}${fs.mountPoint}"
            else
              "mount -t ${fs.fsType} -o ${opts} ${fs.device} ${targetRoot}${fs.mountPoint}";
        }
      ))
      (lib.mkIf (cfg.fileSystemImportCommands != "") {
        fs-import = {
          conditions = deviceConditions;
          tty = "@console";
          script = cfg.fileSystemImportCommands;
        };
      })
    ];

    assertions = [
      {
        assertion = lib.length names == lib.length (lib.unique names);
        message = "boot.initrd: neededForBoot filesystems collide after escaping to finit stanza names";
      }
    ];
  };
}
