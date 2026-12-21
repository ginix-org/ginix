# Turns a machine's configuration into one that boots in qemu, replacing its disks,
# bootloader and swap. Only used by build-vm.nix, which evaluates the machine again with this
# on top.
{
  config,
  options,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.virtualisation;

  hostPkgs = cfg.host.pkgs;

  # Whether a mount names storage the VM does not have: a block device, a label, or a
  # UUID=/PARTUUID=/... tag. Pseudo-filesystems, binds and shares work unchanged.
  deviceTags = [
    "UUID="
    "PARTUUID="
    "LABEL="
    "PARTLABEL="
    "ID="
  ];

  namesADisk =
    fs:
    fs.label != null
    || (
      fs.device != null
      && (lib.hasPrefix "/dev/" fs.device || lib.any (tag: lib.hasPrefix tag fs.device) deviceTags)
    );

  # the kernel console, chosen per architecture in qemu.nix
  serial = config.virtualisation.qemu.serialDevice;

  name = config.networking.hostName;

  runner = hostPkgs.writeShellApplication {
    name = "run-${name}-vm";

    runtimeInputs = [ hostPkgs.coreutils ];

    text = ''
      # a working directory for qemu
      if [ -z "''${VM_STATE_DIR-}" ]; then
        VM_STATE_DIR="$(mktemp -d -t ${name}-vm.XXXXXX)"
        trap 'rm -rf "$VM_STATE_DIR"' EXIT
      else
        mkdir -p "$VM_STATE_DIR"
      fi

      cd "$VM_STATE_DIR"
      ${lib.optionalString (config.virtualisation.qemu.bootMode == "uefi") ''

        # the writable UEFI variables qemu.nix points at
        cp ${pkgs.OVMF.variables} ${config.networking.hostName}-efi-vars.fd
        chmod 0644 ${config.networking.hostName}-efi-vars.fd
      ''}
      echo "${name}: console on this terminal; C-a x to quit" >&2

      exec ${lib.escapeShellArgs config.virtualisation.qemu.argv} "$@"
    '';
  };
in
{
  imports = [ ./qemu.nix ];

  config = {
    # The machine's mounts, with those naming a disk replaced by a tmpfs. Replaced rather than
    # removed: a missing `neededForBoot` mount stalls the boot. The stand-ins start empty
    # every boot.
    virtualisation.fileSystems = lib.mkMerge [
      (lib.mapAttrs
        (
          _: fs:
          if namesADisk fs then
            {
              device = "tmpfs";
              fsType = "tmpfs";
              inherit (fs) neededForBoot;

              # X-mount.mkdir: the root is a fresh tmpfs, so mount points must be created.
              # The machine's options describe its own filesystem and are dropped.
              options = [
                "mode=755"
                "X-mount.mkdir"
              ];
            }
          else
            fs
        )
        (
          lib.filterAttrs (
            mountPoint: _:
            # `/` is replaced below. /nix is dropped: the store comes over 9p, and /nix/var
            # lands on the volatile root.
            mountPoint != "/" && !(lib.hasPrefix "/nix" mountPoint)
          ) cfg.hostFileSystems
        )
      )

      {
        "/" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "mode=755" ];
        };
      }
    ];

    # one definition at VM priority, which replaces the machine's own
    fileSystems = lib.mkVMOverride config.virtualisation.fileSystems;

    # swap is on storage the VM does not have
    swapDevices = lib.mkVMOverride [ ];

    # no bootloader: qemu boots the kernel directly
    providers.bootloader.backend = lib.mkVMOverride "none";

    # syslog to the console, so the boot log continues after syslogd starts.
    # Priority 60 (between plain and mkForce) preserves the old farm-entry
    # precedence: a test's mkForce syslog.conf still wins, a plain one does not.
    services.sysklogd.syslogConf = lib.mkIf config.services.sysklogd.enable (
      lib.mkOverride 60 (
        pkgs.writeText "syslog.conf" ''
          *.* /dev/console

          include /etc/syslog.d/*.conf
        ''
      )
    );

    # A writable store: an overlay over the read-only 9p store, with its upper layer on the
    # tmpfs root. A unit, not a filesystem: it needs its directories created first, and must
    # follow `mount-filesystems`, which mounts /nix/store again.
    providers.services.tmpfiles.rules = [
      {
        path = "/nix/.rw-store";
        type.directory.mode = "0755";
      }
      {
        path = "/nix/.rw-store/upper";
        type.directory.mode = "0755";
      }
      {
        path = "/nix/.rw-store/work";
        type.directory.mode = "0755";
      }
    ];

    providers.services.units.nix-store-writable = {
      description = "overlay a writable layer over the store";

      requires = [
        "tmpfiles-setup"
      ]
      ++ config.providers.services.lib.present [ "mount-filesystems" ];

      type.oneshot.command = toString (
        pkgs.writeShellScript "nix-store-writable" ''
          ${lib.getExe' pkgs.util-linux "mount"} -t overlay overlay \
            -o lowerdir=/nix/.ro-store,upperdir=/nix/.rw-store/upper,workdir=/nix/.rw-store/work \
            /nix/store
        ''
      );
    };

    # Register the closure in the nix database. /nix is dropped (see above), so the database
    # starts empty every boot and every store path is invalid to nix.
    providers.services.units.nix-register-closure = {
      description = "register the system closure in the nix database";

      requires = [
        "tmpfiles-setup"
        "nix-store-writable"
      ];

      type.oneshot.command = toString (
        pkgs.writeShellScript "nix-register-closure" ''
          # skip if /nix/var persists and is already populated
          if [ -s /nix/var/nix/db/db.sqlite ]; then
            exit 0
          fi

          # From the command line: naming it here would make the closure depend on itself.
          reg=$(${lib.getExe' pkgs.gnused "sed"} -n 's/.*regInfo=\([^ ]*\).*/\1/p' /proc/cmdline)

          if [ -z "$reg" ] || [ ! -e "$reg" ]; then
            echo "nix-register-closure: no regInfo= on the kernel command line" >&2
            exit 0
          fi

          # write the database directly; there is no daemon yet
          NIX_REMOTE= ${lib.getExe' pkgs.nix "nix-store"} --load-db < "$reg"
        ''
      );
    };

    # the closure's registration info, passed on the command line
    virtualisation.qemu.kernelParams = [
      "regInfo=${pkgs.closureInfo { rootPaths = [ config.system.topLevel ]; }}/registration"
    ];

    # nix-daemon waits for the database
    providers.services.units.nix-daemon.requires = [ "nix-register-closure" ];

    # A login on the serial console, the runner's terminal. `mkDefault`, so a vmVariant can
    # put something else there. Uses the machine's own users and password hashes.
    providers.services.units."tty-${serial}" = {
      description = lib.mkOverride 900 "login on the serial console";
      requires = lib.mkDefault (
        [ "tmpfiles-setup" ]
        ++ config.providers.services.lib.present [
          "syslogd"
          "elogind"
          "sessiond"
          "seatd"
        ]
      );
      type.service = {
        terminal = true;
        command = lib.mkDefault (
          (import ../services/getty/login.nix { inherit pkgs lib; }).commandFor {
            device = serial;
            inherit (config.services.getty) package args extraArgs;
          }
        );
      };
    };

    # no window: the console is the terminal the runner is attached to
    virtualisation.qemu.extraArgs = [ "-nographic" ];

    # user-mode networking: NAT, with no setup on the host
    virtualisation.qemu.nics.user.args = [
      "user"
      "model=virtio-net-pci"
    ];

    # qemu runs on the host, so it is built for it (qemu.nix defaults to the guest's)
    virtualisation.qemu.package = lib.mkDefault hostPkgs.qemu;

    # 2048 is too little: dbus never becomes ready, with no out-of-memory message.
    virtualisation.memorySize = lib.mkDefault 4096;
    virtualisation.cores = lib.mkDefault 2;

    system.build.vm =
      hostPkgs.runCommand "finix-vm-${name}"
        {
          preferLocalBuild = true;
          meta.mainProgram = "run-${name}-vm";
        }
        ''
          mkdir -p $out/bin
          ln -s ${config.system.topLevel} $out/system
          ln -s ${lib.getExe runner} $out/bin/run-${name}-vm
        '';
  };
}
