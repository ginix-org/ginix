# the FreeBSD s6-rc backend, at eval level
#
# Not a VM test, and deliberately: the test harness boots Linux machines
# under QEMU, and what is FreeBSD-specific here is wiring that evaluation
# decides - which exec, shutdown commands and init paths a FreeBSD node
# gets, whether live switching is offered, and whether the skaware
# overlay applies. All of that is visible in drvPaths and shallow config
# fields, so a cross evaluation says it without building a cross closure
# or booting anything. The stage 1 script itself is exercised by the BSD
# hosts that boot through it, which no harness here can be; what is
# asserted of its text is only the parts a reader would call the point.
#
# Shallow on purpose: forcing initPaths values deep can stack-overflow
# the module system (see tests/modules/default.nix), so keys and the
# shallow strings are all this looks at.
{
  lib,
  pkgs,
  testLib,
}:
let
  sources = import ../../../lon.nix;

  crossPkgs = import sources.nixpkgs {
    localSystem = pkgs.stdenv.hostPlatform;
    crossSystem.config = "x86_64-unknown-freebsd";
    overlays = [ (import ../../../overlays/freebsd-skaware.nix) ];
    config.allowUnsupportedSystem = true;
  };
  crossTestLib = import ../../lib {
    pkgs = crossPkgs;
    inherit (crossPkgs) lib;
  };
  linuxOverlayPkgs = import sources.nixpkgs {
    overlays = [ (import ../../../overlays/freebsd-skaware.nix) ];
  };

  node =
    extra: _:
    {
      s6-rc.enable = true;
      providers.services.backend = "s6-rc";
    }
    // extra;
  freebsdNode = node { s6-rc.freebsd.enable = true; };

  linux = testLib.evalNode "machine" (node { });
  linuxNoSwitch = testLib.evalNode "machine" (node {
    s6-rc.liveSwitch = false;
  });
  freebsd = crossTestLib.evalNode "machine" freebsdNode;
  freebsdNoSwitch = crossTestLib.evalNode "machine" (node {
    s6-rc.freebsd.enable = true;
    s6-rc.liveSwitch = false;
  });

  cfg = eval: eval.config.providers.services;
  execHead = eval: lib.head (cfg eval).exec;
  shutdownOf = eval: (cfg eval).shutdownCommands;
  keysOf = eval: lib.sort (a: b: a < b) (lib.attrNames (cfg eval).initPaths);
  mountCommandOf = eval: lib.toString (cfg eval).units.mount-filesystems.type.oneshot.command;

  stage1Text = builtins.readFile ../../../modules/init/s6-rc/freebsd-stage1.nix;

  check = cond: msg: if cond then "" else msg;

  failures = lib.filter (m: m != "") [
    # the FreeBSD node boots through the stage 1, and only it
    (check (
      lib.hasInfix "s6-freebsd-stage1" (execHead freebsd) && lib.hasSuffix "/bin/init" (execHead freebsd)
    ) "freebsd: exec is not the FreeBSD stage 1's init")
    (check (
      lib.hasSuffix "/bin/poweroff" (shutdownOf freebsd).poweroff
      && lib.hasSuffix "/bin/reboot" (shutdownOf freebsd).reboot
      && lib.hasSuffix "/bin/halt" (shutdownOf freebsd).halt
      && lib.hasInfix "s6-freebsd-stage1" (shutdownOf freebsd).poweroff
      && !(lib.hasInfix "s6-linux-init" (shutdownOf freebsd).poweroff)
    ) "freebsd: shutdown commands are not the stage 1's writers")
    (check (
      keysOf freebsd == [
        "/dev"
        "/dev/mqueue"
        "/dev/pts"
        "/dev/shm"
        "/run"
        "/sys"
        "/sys/fs/cgroup"
      ]
    ) "freebsd: initPaths keys are not the seven baseline claims")
    (check (!(cfg freebsd).ctl.enable) "freebsd: ctl.enable is on, but its binary cannot exist there")
    (check (lib.hasPrefix "${crossPkgs.freebsd.mount.outPath}/bin/mount" (mountCommandOf freebsd)) "freebsd: mount-filesystems does not use the FreeBSD mount")
    (check ((cfg freebsd).s6-rc.database.drvPath != "") "freebsd: no s6-rc database was compiled")

    # the Linux node is untouched by any of it
    (check (
      execHead linux == "/s6-linux-init/bin/init"
    ) "linux: exec is no longer s6-linux-init's init")
    (check (lib.hasInfix "/s6-linux-init/bin/" (shutdownOf linux).poweroff) "linux: shutdown commands moved off s6-linux-init")
    (check (
      lib.elem "/s6-linux-init" (keysOf linux) && lib.elem "/run/s6-rc-fingerprints" (keysOf linux)
    ) "linux: initPaths lost the run-image or fingerprints entries")
    (check (cfg linux).ctl.enable "linux: ctl.enable turned off where its binary exists")
    (check (lib.hasPrefix "${pkgs.util-linux.outPath}/bin/mount" (mountCommandOf linux)) "linux: mount-filesystems does not use the util-linux mount")

    # live switching: offered by default on both, absent when opted out
    (check (
      (cfg linux).switch.supported && (cfg linux).switch.list != null
    ) "linux: live switching is not offered by default")
    (check (
      (cfg freebsd).switch.supported && (cfg freebsd).switch.list != null
    ) "freebsd: live switching is not offered by default")
    (check (
      !(cfg linuxNoSwitch).switch.supported
      && (cfg linuxNoSwitch).switch.list == null
      && (cfg linuxNoSwitch).switch.activate == null
    ) "linux: liveSwitch=false still offers live switching")
    (check (
      !(cfg freebsdNoSwitch).switch.supported && (cfg freebsdNoSwitch).switch.list == null
    ) "freebsd: liveSwitch=false still offers live switching")

    # the stage 1 script carries the load-bearing parts in text form
    (check (lib.hasInfix "set -e" stage1Text) "stage1: does not fail fast")
    (check (lib.hasInfix "on /run" stage1Text) "stage1: /run mount guard is gone")
    (check (
      lib.hasInfix "SIGTERM" stage1Text && lib.hasInfix "SIGINT" stage1Text
    ) "stage1: signal funnel is gone")
    (check (lib.hasInfix "umask 077" stage1Text) "stage1: fifo is no longer made private")
    (check (lib.hasInfix "-pthread" (
      lib.toString (crossPkgs.s6-rc.drvAttrs.LDFLAGS or crossPkgs.s6-rc.LDFLAGS or "")
    )) "overlay: cross s6-rc does not link -pthread")
    (check (lib.hasInfix "pkg-config" (lib.head crossPkgs.s6-rc.nativeBuildInputs).name) "overlay: build-platform pkg-config is not first for cross s6-rc")
    (check (
      linuxOverlayPkgs.s6-rc.drvPath == pkgs.s6-rc.drvPath
    ) "overlay: changes s6-rc on Linux, where it must be a no-op")
  ];

  failuresFile = pkgs.writeText "s6rc-freebsd-failures" (lib.concatStringsSep "\n" failures);
in
pkgs.runCommand "check-services-s6rc-freebsd" { } ''
  if [ -s ${failuresFile} ]; then
    echo "the FreeBSD s6-rc backend is not what the configuration said:" >&2
    cat ${failuresFile} >&2
    exit 1
  fi
  touch $out
''
