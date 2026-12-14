# a BSD stage 1 for s6-rc, standing in for s6-linux-init
#
# s6-linux-init is Linux-only glue: it mounts a tmpfs on /run, unpacks a
# generated run-image holding a scan directory, starts s6-svscan on it,
# then runs rc.init. None of that needs Linux APIs - s6-svscan itself is
# the PID 1 that supervises and reaps, which is all the kernel asks for.
# So on FreeBSD the same shape is a shell script instead of a generated
# tree: mount /run, seed the one service s6 needs before the database
# exists (the shutdown reader), fork the database initialisation off
# beside the scanner, and exec s6-svscan. There is no catch-all logger:
# s6-linux-init wires one through a fifo plus a console holder fd,
# which is exactly the generated-tree machinery being replaced here -
# instead a unit's output goes where s6-svscan's does, the console,
# which is where the catch-all forwarded it in any case.
#
# The database initialisation waits for the scanner's control fifo for
# the same reason the user scope does: s6-rc-init populates the scan
# directory and needs live supervisors to talk to, so it cannot run
# before s6-svscan. Forking it first and exec'ing the scanner is the
# whole trick, and it is the one s6-linux-init performs internally.
#
# Shutdown is the same shape as s6-linux-init-shutdownd's: a supervised
# reader on a fifo. A writer (bin/reboot and friends, which the
# contract's shutdownCommands name) drops one word in; the reader runs
# the shutdown script - bring the set down through s6-rc, then the
# contract's shutdown units - syncs, and hands off to the base system's
# reboot/halt. There is no shutdownd daemon to keep in step with a
# generated fifo protocol, because the reader is this file's own script
# and the protocol is one word.
#
# What this does not do, deliberately: fsck, mounting the root
# filesystem's other partitions, loading kernel modules, setting the
# hostname. On Linux those are likewise not s6-linux-init's - they are
# units (see providers.services' mounts) or the boot loader's. On a
# stock FreeBSD host they are the rc.d early-boot scripts' work; a host
# wiring this stage 1 through its own activation declares the same work
# as ordinary oneshot units, in dependency order. The one piece of it
# that is stage 1's own is /run itself:
# s6-rc's live directory and the scan directory live there, and the
# database's fingerprints are seeded into it before anything starts.
{
  pkgs,
  lib,
  database,
  fingerprintDir ? null,
  live,
  scanDir,
  runFingerprints,
  shutdownScript ? null,
  s6rc,
}:
let
  inherit (pkgs) s6 coreutils;

  fifo = "/run/s6-shutdownd.fifo";

  # the way down, as one script: everything the database knows about,
  # brought down in dependency order, then the shutdown units, then a
  # sync. The final reboot/halt is the reader's, once this finishes.
  #
  # Failures are logged and shutdown continues regardless: a set that
  # would not come down cleanly is still better than a machine that
  # will not go down at all, and the request that reached us has
  # already been accepted.
  shutdownStep = lib.optionalString (shutdownScript != null) ''
    ${shutdownScript} || echo "shutdown units failed; continuing shutdown" >&2
  '';

  rcShutdown = pkgs.writeShellScript "s6-freebsd-rc.shutdown" ''
    exec >/dev/console 2>&1
    ${lib.getExe' s6rc "s6-rc"} -l ${live} -v2 -t 30000 -bDa change \
      || echo "s6-rc: bringing the set down failed; continuing shutdown" >&2
    ${shutdownStep}
    ${lib.getExe' coreutils "sync"}
  '';

  # the reader takes one request per line, the verb first and whatever
  # arguments the requesting command was given after it
  shutdownd = pkgs.writeShellScript "s6-freebsd-shutdownd" ''
    while :; do
      while read -r verb args; do
        case "$verb" in
          reboot)
            ${rcShutdown}
            exec ${lib.getExe' pkgs.freebsd.reboot "reboot"} -q $args
            ;;
          poweroff)
            ${rcShutdown}
            exec ${lib.getExe' pkgs.freebsd.reboot "halt"} -p -q $args
            ;;
          halt)
            ${rcShutdown}
            exec ${lib.getExe' pkgs.freebsd.reboot "halt"} -q $args
            ;;
          *)
            echo "s6-freebsd-shutdownd: ignoring unknown request: $verb $args" >&2
            ;;
        esac
      done < ${fifo}
    done
  '';

  # one request on the fifo. The -p test first, because writing to a path
  # which is not a fifo creates a regular file and reports success; RDWR,
  # because a plain write-open blocks until a reader opens its end.
  writeRequest =
    name: verb:
    pkgs.writeShellScript name ''
      if [ ! -p ${fifo} ]; then
        echo "${name}: ${fifo} is not a fifo; request not delivered" >&2
        exit 1
      fi
      exec 3<>${fifo}
      printf '%s\n' "${verb} $*" >&3
    '';

  shutdownCommand = verb: writeRequest "s6-freebsd-${verb}" verb;

  # what s6-svscan runs instead of stopping everything at once when PID 1
  # is signalled. shutdown(8) sends SIGTERM expecting init to run the
  # shutdown path; Ctrl-Alt-Del sends SIGINT expecting a halt. Planting
  # these before the exec funnels both into the fifo protocol above, so
  # a signalled init still brings the set down in order, runs the
  # shutdown units, syncs, and only then hands off - instead of the
  # scanner's default, which stops every service at once and exits
  # PID 1 into a panic.
  signalCommand = verb: writeRequest "s6-freebsd-signal-${verb}" verb;

  stage1 = pkgs.writeShellScript "s6-freebsd-stage1" ''
    set -e
    exec >/dev/console 2>&1

    # for the units' own base tools, after the store tools above
    export PATH=${
      lib.makeBinPath [
        coreutils
        s6
        s6rc
      ]
    }:/sbin:/bin:/usr/sbin:/usr/bin

    # /run is the live directory's home and does not exist as a
    # filesystem until something mounts it. Mount only when nothing is
    # mounted there yet: a second tmpfs stacks on top and hides what
    # activation already put in the first one, current-system included.
    ${lib.getExe' coreutils "mkdir"} -p /run
    if ! ${lib.getExe' pkgs.freebsd.mount "mount"} | ${lib.getExe' pkgs.gnugrep "grep"} -q ' on /run '; then
      ${lib.getExe' pkgs.freebsd.mount "mount"} -t tmpfs tmpfs /run
    fi

    # /run may instead be pre-populated (activation mounted it) or a
    # plain directory on a persistent root. Nothing is running yet
    # either way, so start from nothing: s6-rc-init refuses a live
    # directory which already exists, stale service directories would
    # be resurrected by the scanner before s6-rc had any say, and
    # stale fingerprints would describe units this boot never started.
    ${lib.getExe' coreutils "rm"} -rf ${scanDir} ${live} ${runFingerprints}
    ${lib.getExe' coreutils "mkdir"} -p ${scanDir} ${runFingerprints}

    ${lib.optionalString (fingerprintDir != null) ''
      ${lib.getExe' coreutils "cp"} -a ${fingerprintDir}/. ${runFingerprints}/
    ''}

    ${lib.getExe' coreutils "rm"} -rf ${fifo}
    (umask 077; ${lib.getExe' coreutils "mkfifo"} ${fifo})

    # the one service that must exist before the database does.
    # s6-rc-init populates the scan directory from the database without
    # clearing it, so this survives beside the units it installs.
    ${lib.getExe' coreutils "mkdir"} -p ${scanDir}/shutdownd
    ${lib.getExe' coreutils "ln"} -sf ${shutdownd} ${scanDir}/shutdownd/run

    # the signal funnel, planted before the exec so it is there when
    # s6-svscan starts listening for signals
    ${lib.getExe' coreutils "mkdir"} -p ${scanDir}/.s6-svscan
    ${lib.getExe' coreutils "ln"} -sf ${signalCommand "poweroff"} ${scanDir}/.s6-svscan/SIGTERM
    ${lib.getExe' coreutils "ln"} -sf ${signalCommand "halt"} ${scanDir}/.s6-svscan/SIGINT

    (
      # bounded, because a scanner which never becomes ready is a dead
      # machine either way and spinning here at 20Hz helps nobody
      tries=0
      while [ ! -p ${scanDir}/.s6-svscan/control ]; do
        tries=$((tries + 1))
        if [ "$tries" -gt 600 ]; then
          echo "s6-rc: s6-svscan never became ready; no services started" >&2
          exit 1
        fi
        ${lib.getExe' coreutils "sleep"} 0.05
      done

      # retried from a clean live directory: a first attempt which got
      # part-way leaves one s6-rc-init will refuse the second time
      attempt=0
      until ${lib.getExe' s6rc "s6-rc-init"} -c ${database}/db -l ${live} ${scanDir}; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge 3 ]; then
          echo "s6-rc: database initialisation failed; no services started" >&2
          exit 1
        fi
        ${lib.getExe' coreutils "rm"} -rf ${live}
        ${lib.getExe' coreutils "sleep"} 1
      done

      ${lib.getExe' s6rc "s6-rc"} -l ${live} -v2 -up change everything \
        || echo "s6-rc: bringing the set up failed" >&2
    ) &

    exec ${lib.getExe' s6 "s6-svscan"} ${scanDir}
  '';
in
pkgs.runCommand "s6-freebsd-stage1" { } ''
  mkdir -p $out/bin
  ln -s ${stage1} $out/bin/init
  ln -s ${shutdownCommand "reboot"} $out/bin/reboot
  ln -s ${shutdownCommand "poweroff"} $out/bin/poweroff
  ln -s ${shutdownCommand "halt"} $out/bin/halt
  ln -s ${rcShutdown} $out/bin/rc.shutdown
''
