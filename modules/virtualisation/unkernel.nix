{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.virtualisation.unkernel;
  hostPkgs = pkgs.buildPackages;

  dashBin = lib.getExe config.programs.sh.package;

  # The exec chain's first link, and the only part of it a finix system can own: unkernel's
  # base initramfs pivot-roots into the overlay and execs this as PID 1 wherever the image
  # ships one, so it runs the kw layer's early setup (cgroup2, devpts, device groups) and
  # then execs the system's own init, which replaces this process with the service manager.
  # Staying PID 1 around a child init fights every backend's PID 1 assumptions (reaping,
  # signals), so there is no mode in which this shell stays.
  #
  # Which generation to exec is the pointer activation left in the overlay upper, when it
  # names one that still runs; /run is a fresh tmpfs every boot, so nothing there can carry
  # it across a reboot, and the /etc symlink is the one place that survives both. The image's
  # own generation is the fallback for a first boot and for a pointer whose store path is
  # gone - which is what a fresh image over an old data disk looks like. The host runner
  # must not also put finix_system= on the kernel command line: finix-init believes that
  # first, and it would pin every boot to the image's generation.
  kwInit = hostPkgs.writeScript "kw-init" ''
    #!${dashBin}
    export PATH=/run/kw-lower/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    system=${config.system.topLevel}
    if [ -L /etc/finix-system ]; then
      target=$(readlink /etc/finix-system)
      case $target in
        /*) ;;
        *) target=/etc/$target ;;
      esac
      if [ -x "$target/init" ]; then
        system=$target
      fi
    fi
    echo "kw-init: finix system $system" >/dev/console
    /usr/lib/kw/rc
    /usr/lib/kw/welcome
    export FINIX_SYSTEM=$system
    exec "$system/init"
  '';

  closure = hostPkgs.closureInfo {
    rootPaths = [ config.system.topLevel ] ++ cfg.extraStorePaths;
  };

  copiesScript = lib.concatMapStringsSep "\n" (copy: ''
    cp -r ${copy.source} root/nix/store/${builtins.baseNameOf copy.target}
    awk -v s=${copy.source} -v t=${copy.target} '
      /^\// {
        p = $0; getline h; getline sz; getline der; getline n
        for (i = 1; i <= n; i++) { getline r; refs[i] = r }
        if (p != s) next
        print t; print h; print sz; print ""; print n
        for (i = 1; i <= n; i++) print refs[i]
      }' ${closure}/registration >> root/registration
    grep -qx ${copy.target} root/registration
  '') cfg.storeCopies;

  # The read-only lower layer unkernel mounts as `kwroot`. The closure is copied in whole -
  # there is no host store to fall back to, over HTTP or on disk - and `/registration` beside
  # it is that closure's database record, for a guest daemon to load on first boot. The base initramfs
  # checks the merged root before exec'ing kw-init, which is why the image must carry a
  # runnable /bin/sh (the closure's own shell, not a name that happens to exist on the
  # builder) and the mountpoint directories its mount --moves land on.
  unkernelImage =
    hostPkgs.runCommand "${cfg.distroName}-rootfs.erofs"
      {
        nativeBuildInputs = [ hostPkgs.erofs-utils ];
        passthru.toplevel = config.system.topLevel;
      }
      ''
        mkdir -p root/nix/store root/usr/local/sbin root/usr/lib root/bin \
          root/dev/pts root/dev/shm root/proc root/sys/fs/cgroup root/run root/tmp
        ln -s ${dashBin} root/bin/sh
        xargs -I % cp -a --reflink=auto % -t root/nix/store/ < ${closure}/store-paths
        cp ${closure}/registration root/registration
        chmod u+w root/registration
        ${copiesScript}
        printf '%s' ${lib.escapeShellArg cfg.distroName} > root/usr/lib/kw-distro
        printf '%s' ${lib.escapeShellArg "${cfg.distroName}-1"} > root/usr/lib/kw-image
        cp ${kwInit} root/usr/local/sbin/kw-init
        chmod 755 root/usr/local/sbin/kw-init
        test -L root/bin/sh
        test -x root/usr/local/sbin/kw-init
        test -s root/registration
        grep -q FINIX_SYSTEM root/usr/local/sbin/kw-init
        mkfs.erofs -Lkwroot -z${cfg.compression} -C65536 $out root
        fsck.erofs -d0 $out
      '';
in
{
  options.virtualisation.unkernel = {
    enable = lib.mkEnableOption "booting on unkernel (Linux-as-WASM)";

    distroName = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9]+";
      default = "ginix";
      description = ''
        Name written to /usr/lib/kw-distro in the image. Unkernel's base initramfs keys the
        overlay upper on this name, so it is the identity of the data disk's state: renaming
        it starts that disk over under a fresh upper.
      '';
    };

    compression = lib.mkOption {
      type = lib.types.enum [
        "lz4"
        "lz4hc"
        "lzma"
      ];
      default = "lz4";
      description = ''
        EROFS compression algorithm for the image. The kernel must support it; unkernel
        builds with LZ4 and LZMA. Images use 64K physical clusters, as the 4K default
        compresses static binaries poorly.
      '';
    };

    extraStorePaths = lib.mkOption {
      type = lib.types.listOf (lib.types.coercedTo lib.types.package (x: "${x}") lib.types.str);
      default = [ ];
      description = ''
        Paths copied into the image's store beside the top level's closure, and registered
        in the image's `/registration` with it. For payloads a guest must evaluate or build
        against before anything has been substituted - source trees are the usual case.
        Registration is only trustworthy for what the image carries: a path registered here
        whose contents were never copied is a valid-path lie the guest daemon will believe.
      '';
    };

    storeCopies = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            source = lib.mkOption {
              type = lib.types.coercedTo lib.types.package (x: "${x}") lib.types.str;
              description = "Output whose contents are placed at `target`.";
            };
            target = lib.mkOption {
              type = lib.types.strMatching "/nix/store/[0-9a-z]{32}-.+";
              description = ''
                Store path the contents are placed and registered at, carrying the
                source's hash and references. The source is expected to be in the
                image's closure already, so its registration record is the one copied.
              '';
            };
          };
        }
      );
      default = [ ];
      description = ''
        Outputs placed at other store paths, registered with the source's record. For a
        derivation the guest must be able to realise but cannot build or substitute -
        the same program under the path a differently-evaluated derivation expects.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # The kernel is unkernel's, fixed upstream; there is nothing to build or boot from a
    # bootloader, and the base initramfs has already made the root an overlay by the time
    # kw-init runs. Defaults only: a machine that says otherwise keeps what it said.
    boot.kernel.enable = lib.mkDefault false;
    boot.initrd.enable = lib.mkDefault false;
    boot.bootspec.enable = lib.mkDefault false;

    fileSystems."/" = lib.mkDefault {
      device = "none";
      fsType = "overlay";
    };

    # The host side of a guest session - `vm.exec()` and friends - is this server, served
    # from the kw layer the base mounts over the image. It is not in the image and cannot
    # be built here; an image booted without unkernel under it has neither unit's binary.
    providers.services.units = {
      kwbox-tty-serve = {
        description = "unkernel kwbox tty server";
        requires = config.providers.services.lib.present [ "tmpfiles-setup" ];
        type.service.command = pkgs.writeShellScript "kwbox-tty-serve" ''
          exec /usr/bin/kwbox tty serve
        '';
      };

      kw-shutdown = {
        description = "unkernel data disk shutdown";
        type.shutdown.command = pkgs.writeShellScript "kw-shutdown" ''
          exec /usr/lib/kw/shutdown
        '';
      };
    };

    # Survives setup-etc.sh, which only removes /etc symlinks into /etc/static and files it
    # copied itself; a symlink into the store is neither.
    system.activation.scripts.unkernel = ''
      mkdir -p /etc
      ln -sfn "$(readlink -f "$systemConfig")" /etc/finix-system
    '';

    # `switch-to-configuration boot` exits before activation, on purpose: on a bootloader
    # machine the running system is untouched until the next boot. There is no bootloader
    # here - making a configuration the boot default is this symlink, and the hook named
    # for that job is the only place it can be written on that path. Defaults, so a machine
    # with a real bootloader of its own keeps it and never reaches this code.
    providers.bootloader.backend = lib.mkDefault "script";
    providers.bootloader.installHook = lib.mkDefault (
      pkgs.writeShellScript "unkernel-install-hook" ''
        mkdir -p /etc
        ln -sfn "$(readlink -f "$1")" /etc/finix-system
      ''
    );

    system.build.unkernelImage = unkernelImage;
  };
}
