{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.udev;
  devices = config.providers.devices;

  # Udev has a 512-character limit for ENV{PATH}, so create a symlink
  # tree to work around this.
  udevPath = pkgs.buildEnv {
    name = "udev-path";
    paths = cfg.path;
    pathsToLink = [
      "/bin"
      "/sbin"
    ];
    ignoreCollisions = true;
  };

  # Perform substitutions in all udev rules files.
  udevRulesFor =
    {
      name,
      udevPackages,
      udevPath,
      udev,
      binPackages,
    }:
    pkgs.runCommand name
      {
        preferLocalBuild = true;
        allowSubstitutes = false;
        packages = lib.unique (map toString udevPackages);
      }
      ''
        mkdir -p $out
        shopt -s nullglob
        set +o pipefail

        # Set a reasonable $PATH for programs called by udev rules.
        echo 'ENV{PATH}="${udevPath}/bin:${udevPath}/sbin"' > $out/00-path.rules

        # Add the udev rules from other packages.
        for i in $packages; do
          echo "Adding rules for package $i"
          for j in $i/{etc,lib,var/lib}/udev/rules.d/*; do
            echo "Copying $j to $out/$(basename $j)"
            cat $j > $out/$(basename $j)
          done
        done

        # Fix some paths in the standard udev rules.  Hacky.
        for i in $out/*.rules; do
          substituteInPlace $i \
            --replace-quiet \"/sbin/modprobe \"${lib.getExe' pkgs.kmod "modprobe"} \
            --replace-quiet \"/sbin/mdadm \"${pkgs.mdadm}/sbin/mdadm \
            --replace-quiet \"/sbin/blkid \"${pkgs.util-linux}/sbin/blkid \
            --replace-quiet \"/bin/mount \"${pkgs.util-linux}/bin/mount \
            --replace-quiet /usr/bin/readlink ${lib.getExe' config.programs.coreutils.package "readline"} \
            --replace-quiet /usr/bin/cat ${lib.getExe' config.programs.coreutils.package "cat"} \
            --replace-quiet /usr/bin/basename ${lib.getExe' config.programs.coreutils.package "basename"} 2>/dev/null
        done

        echo -n "Checking that all programs called by relative paths in udev rules exist in ${udev}/lib/udev... "
        import_progs=$(grep 'IMPORT{program}="[^/$]' $out/* |
          sed -e 's/.*IMPORT{program}="\([^ "]*\)[ "].*/\1/' | uniq)
        run_progs=$(grep -v '^[[:space:]]*#' $out/* | grep 'RUN+="[^/$]' |
          sed -e 's/.*RUN+="\([^ "]*\)[ "].*/\1/' | uniq)
        for i in $import_progs $run_progs; do
          if [[ ! -x ${udev}/lib/udev/$i && ! $i =~ socket:.* ]]; then
            echo "FAIL"
            echo "$i is called in udev rules but not installed by udev"
            exit 1
          fi
        done
        echo "OK"

        echo -n "Checking that all programs called by absolute paths in udev rules exist... "
        import_progs=$(grep 'IMPORT{program}="/' $out/* |
          sed -e 's/.*IMPORT{program}="\([^ "]*\)[ "].*/\1/' | uniq)
        run_progs=$(grep -v '^[[:space:]]*#' $out/* | grep 'RUN+="/' |
          sed -e 's/.*RUN+="\([^ "]*\)[ "].*/\1/' | uniq)
        for i in $import_progs $run_progs; do
          if [[ ! -x $i ]]; then
            echo "FAIL"
            echo "$i is called in udev rules but is not executable or does not exist"
            exit 1
          fi
        done
        echo "OK"

        filesToFixup="$(for i in "$out"/*; do
          # list all files referring to (/usr)/bin paths, but allow references to /bin/sh.
          grep -P -l '\B(?!\/bin\/sh\b)(\/usr)?\/bin(?:\/.*)?' "$i" || :
        done)"

        if [ -n "$filesToFixup" ]; then
          echo "Consider fixing the following udev rules:"
          echo "$filesToFixup" | while read localFile; do
            remoteFile="origin unknown"
            for i in ${toString binPackages}; do
              for j in "$i"/*/udev/rules.d/*; do
                [ -e "$out/$(basename "$j")" ] || continue
                [ "$(basename "$j")" = "$(basename "$localFile")" ] || continue
                remoteFile="originally from $j"
                break 2
              done
            done
            refs="$(
              grep -o '\B\(/usr\)\?/s\?bin/[^ "]\+' "$localFile" \
                | sed -e ':r;N;''${s/\n/ and /;br};s/\n/, /g;br'
            )"
            echo "$localFile ($remoteFile) contains references to $refs."
          done
          exit 1
        fi
      '';

  initrdUdevRules = pkgs.runCommand "initrd-udev-rules" { } ''
    mkdir -p $out/etc/udev/rules.d
    for f in 60-cdrom_id 60-persistent-storage 75-net-description 80-drivers; do # 80-net-setup-link; do
      cp ${pkgs.eudev}/var/lib/udev/rules.d/$f.rules $out/etc/udev/rules.d
    done
  '';

  udevRulesEarly = udevRulesFor {
    name = "udev-rules";
    udevPackages = [ initrdUdevRules ];
    binPackages = [ initrdUdevRules ];
    udev = pkgs.eudev;

    inherit udevPath;
  };

  hwdbBin =
    pkgs.runCommand "hwdb.bin"
      {
        preferLocalBuild = true;
        allowSubstitutes = false;
        # the daemon's eudev, not `pkgs.udev` (systemd's libudev, which has no hwdb files)
        packages = lib.unique (map toString ([ cfg.package ] ++ devices.rules.packages));
      }
      ''
        mkdir -p etc/udev/hwdb.d
        for i in $packages; do
          echo "Adding hwdb files for package $i"
          for j in $i/{etc,lib,var/lib}/udev/hwdb.d/*; do
            # A copy, not a symlink: since eudev 3.3.0 `--root` resolves links inside the
            # root, so a link to /nix/store is looked for under $(pwd)/nix/store, every file
            # is skipped, and no hwdb.bin is written.
            cp $j etc/udev/hwdb.d/$(basename $j)
          done
        done

        echo "Generating hwdb database..."
        # hwdb --update doesn't return error code even on errors!
        res="$(${pkgs.buildPackages.eudev}/bin/udevadm hwdb --update --root $(pwd) 2>&1)"
        echo "$res"
        [ -z "$(echo "$res" | egrep '^Error')" ]
        mv etc/udev/hwdb.bin $out
      '';
in
{
  imports = [
    ./providers.devices.nix
    ./providers.services.nix
  ];

  options.services.udev = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable [eudev](${pkgs.eudev.meta.homepage}) as a system service.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      # 3.2.15 or newer: the initrd's udevd uses `--ready-notify` (see the assertion below)
      default = pkgs.eudev;
      defaultText = lib.literalExpression "pkgs.eudev";
      description = ''
        The package to use for `eudev`.
      '';
    };

    debug = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable debug logging.
      '';
    };

    # packages: see providers.devices.rules.packages

    path = lib.mkOption {
      type = with lib.types; listOf path;
      default = [ ];
      description = ''
        Packages added to the {env}`PATH` environment variable when
        executing programs from Udev rules.

        coreutils, gnu{sed,grep}, util-linux
        automatically included.
      '';
    };
  };

  config = lib.mkIfKernel config "services.udev" [ "linux" ] {
    # the initrd's udevd uses `--ready-notify=%n`, added in 3.2.15
    assertions = [
      {
        assertion = lib.versionAtLeast cfg.package.version "3.2.15";
        message = "eudev has to be version >= 3.2.15";
      }
    ];

    # services.udev.packages = [ extraUdevRules extraHwdbFile ];
    services.udev.path = [
      config.programs.coreutils.package
      pkgs.gnused
      pkgs.gnugrep
      pkgs.util-linux
      cfg.package
    ];

    environment.etc."udev/hwdb.bin" = lib.mkIf (devices.rules.packages != [ ]) { source = hwdbBin; };
    environment.etc."udev/rules.d".source = udevRulesFor {
      name = "udev-rules";
      udevPackages = [ cfg.package ] ++ devices.rules.udevPackages;
      binPackages = [ cfg.package ] ++ devices.rules.udevPackages;
      udev = cfg.package;

      inherit udevPath;
    };

    system.switch.inhibitors.device-manager = "udev";

    # build out the default initramfs image
    boot.initrd = {
      path = [ config.services.udev.package ];

      contents = [
        {
          target = "/etc/udev/rules.d";
          source = udevRulesEarly;
        }
        { source = "${pkgs.eudev}/lib/udev"; }
      ];
    };

    providers.services.initrd.units = {
      udevd = {
        description = "device event daemon (udevd)";
        requires = [ "kernel-modules" ];
        # udevd's flag takes the descriptor joined by `=`, which the contract cannot express
        type.service.command = "udevd";
      };

      udev-coldplug = {
        description = "coldplug devices (udev)";
        requires = [ "udevd" ];
        type.oneshot.command = toString (
          pkgs.writeScript "udev-coldplug" ''
            #!/bin/sh
            # udevd forks before its control socket exists; wait for it
            until udevadm control --reload 2>/dev/null; do sleep 0.1; done
            udevadm trigger -c add -t devices
            udevadm trigger -c add -t subsystems
          ''
        );
      };

      udev-settle = {
        description = "wait for udev's events";
        requires = [ "udev-coldplug" ];
        type.oneshot.command = "udevadm settle -t 30";
      };
    };
  };
}
