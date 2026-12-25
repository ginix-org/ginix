# A providers.services implementation backed by systemd.
#
# systemd only supervises `providers.services` units here. harmonix's own device manager, login
# manager, logger and tmpfiles stay in place.
#
# So only a curated set of systemd's units is linked, and none of its `*.target.wants`
# directories, which would start journald, udevd and the rest. Based on nixos's
# `upstreamSystemUnits` (nixos/modules/system/boot/systemd.nix).
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;
  scfg = config.init.systemd;

  # the users whose trees systemd supervises
  systemdUsers = cfg.user.usersOf "systemd";

  kindOf = unit: lib.head (lib.attrNames unit.type);
  variantOf = unit: unit.type.${kindOf unit};
  readinessOf = unit: lib.head (lib.attrNames (variantOf unit).readiness);

  waitKindOf =
    unit:
    if kindOf unit == "service" && readinessOf unit == "waitFor" then
      lib.head (lib.attrNames (variantOf unit).readiness.waitFor)
    else
      null;

  readinessLib = import ../../providers/services/readiness.nix { inherit pkgs lib; };
  shutdownLib = import ../../providers/services/shutdown.nix { inherit pkgs lib; };

  bootSide = shutdownLib.bootSideOf cfg.units;

  # the same shutdown script every backend uses; see providers/services/shutdown.nix
  shutdownScript = shutdownLib.scriptFor cfg;

  # ---- naming ----
  #
  # Every unit is prefixed, so it cannot replace one of systemd's own (`rescue`, `emergency`).
  # `harmonix-*` is also how `ctl.status` and `switch.list` select our units.
  prefix = "harmonix-";

  # every unit is a `.service`; oneshots use `Type=oneshot`
  unitOf = name: _: "${prefix}${name}.service";

  # A dependency's unit name, looked up in the unit's own tree (system or a user's).
  unitIn =
    scope: name: if scope ? ${name} then unitOf name scope.${name} else "${prefix}${name}.service";

  rootTarget = "${prefix}default.target";
  latchService = "${prefix}shutdown.service";

  # ---- rendering ----

  # Quoted, or `Environment=A=b c` silently drops the value after the space.
  envValue = v: ''"'' + lib.escape [ ''"'' "\\" ] (toString v) + ''"'';

  section =
    heading: lines:
    "[${heading}]\n" + lib.concatMapStrings (l: l + "\n") (lib.filter (l: l != null) lines);

  # Dependencies as `Requires=` plus `After=`. Without `After=` both start at once; `Wants=`
  # would not wait for readiness. Not `BindsTo=`, which would stop a unit when its dependency
  # stops. An explicitly stopped dependency still propagates; `switch.deactivate` handles that.
  depsOf =
    scope: name: unit:
    map (unitIn scope) unit.requires;

  unitSection =
    scope: name: unit:
    let
      deps = depsOf scope name unit;
    in
    section "Unit" (
      [ "Description=${unit.description}" ]
      ++ lib.optionals (deps != [ ]) [
        "Requires=${lib.concatStringsSep " " deps}"
        "After=${lib.concatStringsSep " " deps}"
      ]

      # Restart forever, like the other backends. Belongs in [Unit]; in [Service] it is ignored.
      ++ lib.optional (kindOf unit == "service") "StartLimitIntervalSec=0"
    );

  # Readiness as `Type=`:
  # - notify: `Type=notify`
  # - fork: `Type=simple`
  # - waitFor.pidfile: `Type=forking` with `PIDFile=`
  # - other waitFor kinds: `Type=simple` plus the readiness command as `ExecStartPost=`, which
  #   `After=` waits for.
  typeLines =
    name: unit:
    let
      v = variantOf unit;
      wait = waitKindOf unit;
      ready = readinessOf unit;
    in
    if kindOf unit == "oneshot" then
      [
        "Type=oneshot"

        # stays active after exit, so later dependents do not re-run it
        "RemainAfterExit=yes"
      ]
    else
      (
        if ready == "notify" then
          [ "Type=notify" ]
        else if wait == "pidfile" then
          [
            "Type=forking"
            "PIDFile=${v.readiness.waitFor.pidfile.file}"
          ]
        else
          [ "Type=simple" ]
      )
      ++ lib.optional (
        wait != null && wait != "pidfile"
      ) "ExecStartPost=${readinessLib.scriptFor name v.readiness}"
      ++ [
        "Restart=always"

        # A restart must not restart dependents. Without this, `Requires=` propagates it.
        "RestartMode=direct"
      ];

  # The command, or a wrapper that pipes stdout and stderr to the unit's logger and then execs it,
  # so the command stays the main process. `logs`: unit name -> logger argv or null.
  execOf =
    logs: name: unit:
    let
      argv = logs.${name} or null;
    in
    if argv == null then
      (variantOf unit).command
    else
      toString (
        pkgs.writeShellScript "${name}-logged" ''
          exec > >(exec ${lib.escapeShellArgs argv}) 2>&1
          exec ${(variantOf unit).command}
        ''
      );

  serviceSection =
    logs: name: unit:
    let
      v = variantOf unit;
      # one clock: TimeoutStopSec is the SIGTERM-to-SIGKILL delay, driven by timeoutKill
      # where set and by stopTimeout otherwise, as on finit and dinit
      killTimeout = if (v.timeoutKill or null) != null then v.timeoutKill else (v.stopTimeout or null);
    in
    section "Service" (
      typeLines name unit
      ++ [ "ExecStart=${execOf logs name unit}" ]
      ++ lib.optional (unit.user != null) "User=${unit.user}"
      ++ lib.optional (unit.group != null) "Group=${unit.group}"

      ++ lib.optional (unit.path != [ ]) "Environment=${envValue "PATH=${lib.makeBinPath unit.path}"}"
      ++ lib.mapAttrsToList (k: v': "Environment=${envValue "${k}=${toString v'}"}") unit.environment
      # always set: systemd defaults to 90s, the contract to no limit
      ++ [
        "TimeoutStartSec=${if v.startTimeout or null == null then "infinity" else toString v.startTimeout}"
      ]
      ++ lib.optional (killTimeout != null) "TimeoutStopSec=${toString killTimeout}"

      # There is no journald, so the default `journal` output would be lost. `syslog` is an
      # alias for `journal` since systemd 246.
      ++ [
        "StandardOutput=${scfg.standardOutput}"
        "StandardError=${scfg.standardOutput}"
      ]
    );

  renderUnit =
    scope: logs: name: unit:
    unitSection scope name unit + "\n" + serviceSection logs name unit;

  # Units that require nothing. The latch starts before them, so it stops after everything.
  roots = lib.mapAttrsToList unitOf (lib.filterAttrs (_: u: u.requires == [ ]) bootSide);

  # Runs the shutdown script as its `ExecStop=`. `DefaultDependencies=no` so it stops after the
  # other units, not before.
  latchText = ''
    [Unit]
    Description=harmonix shutdown sequence
    DefaultDependencies=no
    Conflicts=shutdown.target
    Before=shutdown.target ${lib.concatStringsSep " " roots}

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=${lib.getExe' pkgs.coreutils "true"}
    ExecStop=${shutdownScript}
  '';

  # The root target wants every unit, since systemd never starts a unit nothing pulls in.
  # `Wants=`, so one failing unit does not fail the boot.
  rootText = ''
    [Unit]
    Description=harmonix default target
  '';

  # ---- the unit tree ----

  # systemd's own units we link. Excluded: everything harmonix provides itself (udev, logind,
  # journald, tmpfiles, dbus, sysctl, modules-load, remount-fs) and the sleep units, which would
  # compete with elogind.
  upstreamUnits = [
    # special targets systemd refers to by name; empty here
    "basic.target"
    "sysinit.target"
    "sockets.target"
    "paths.target"
    "timers.target"
    "slices.target"
    "user.slice"
    "local-fs.target"
    "local-fs-pre.target"
    "remote-fs.target"
    "swap.target"
    "multi-user.target"
    "graphical.target"
    "getty.target"
    "getty-pre.target"
    "network.target"
    "network-pre.target"
    "network-online.target"
    "nss-lookup.target"
    "nss-user-lookup.target"
    "time-set.target"
    "time-sync.target"
    "sound.target"
    "bluetooth.target"
    "printer.target"
    "smartcard.target"

    # shutdown. All are needed, or `systemctl poweroff` fails to enqueue.
    "shutdown.target"
    "umount.target"
    "final.target"
    "exit.target"
    "systemd-exit.service"
    "reboot.target"
    "systemd-reboot.service"
    "poweroff.target"
    "systemd-poweroff.service"
    "halt.target"
    "systemd-halt.service"
    "kexec.target"
    "systemd-kexec.service"

    # a console shell when boot fails
    "emergency.target"
    "emergency.service"
    "rescue.target"
    "rescue.service"
  ];

  ourUnits =
    lib.mapAttrs' (
      name: unit:
      lib.nameValuePair (unitOf name unit) (
        renderUnit bootSide config.providers.services.log.commands name unit
      )
    ) bootSide
    // {
      ${rootTarget} = rootText;
    }
    // lib.optionalAttrs (shutdownScript != null) {
      ${latchService} = latchText;
    };

  # everything the root target wants
  wanted = lib.attrNames ourUnits;

  # ---- the system bus ----
  #
  # pid 1 only connects to the system bus once units named `dbus.socket` and `dbus.service` are
  # running. Without that connection, unprivileged `systemctl` fails, including the one a
  # session uses to start its user manager. harmonix's bus is `harmonix-dbus.service`, so both names
  # are provided here.
  #
  # `dbus.service` is a symlink to the real unit.
  busAlias = "${prefix}dbus.service";

  # A stub `dbus.socket` on an unused abstract address. harmonix's dbus binds its own socket, so
  # there is nothing to alias.
  #
  # `Service=` must name the bus: a socket only counts as running while its service runs.
  # Do not add `After=` on the bus. `Service=` already orders the socket first, and `After=`
  # creates a cycle that stops the bus from starting.
  busStubSocket = ''
    [Unit]
    Description=the name pid 1 looks for before it will use the system bus
    Documentation=man:systemd.socket(5)
    Requires=${busAlias}

    [Socket]
    ListenStream=@harmonix-systemd-bus-stub
    Service=${busAlias}
  '';

  # The dbus policy that lets pid 1 own `org.freedesktop.systemd1`. Only this file, not the
  # whole package, whose other names (login1, ...) elogind provides.
  busPolicy = pkgs.runCommandLocal "harmonix-systemd-bus-policy" { } ''
    mkdir -p $out/share/dbus-1/system.d
    ln -s ${scfg.package}/share/dbus-1/system.d/org.freedesktop.systemd1.conf \
      $out/share/dbus-1/system.d/
  '';

  # systemd's polkit actions, which polkit must know before the user-manager rule below can
  # apply. A missing action is also reported as "Access denied". Only this file, as with
  # `busPolicy`.
  polkitActions = pkgs.runCommandLocal "harmonix-systemd-polkit-actions" { } ''
    mkdir -p $out/share/polkit-1/actions
    ln -s ${scfg.package}/share/polkit-1/actions/org.freedesktop.systemd1.policy \
      $out/share/polkit-1/actions/
  '';

  # only with a dbus unit, or the alias would dangle
  busNames = bootSide ? dbus;

  unitDir = pkgs.runCommandLocal "harmonix-systemd-units" { } ''
    mkdir -p $out "$out/${rootTarget}.wants"

    for u in ${lib.escapeShellArgs upstreamUnits}; do
      src=${scfg.package}/example/systemd/system/"$u"
      if [ ! -e "$src" ]; then
        echo "harmonix systemd backend: ${scfg.package} ships no $u" >&2
        exit 1
      fi
      ln -s "$src" "$out/$u"
    done

    ${lib.concatStrings (
      lib.mapAttrsToList (
        file: text: "ln -s ${pkgs.writeText "harmonix-unit-${file}" text} $out/${file}\n"
      ) ourUnits
    )}

    # a symlink, not `--unit=`, so `default.target` works as usual in systemctl
    ln -s ${rootTarget} $out/default.target

    # the per-user manager template; sessions start and stop instances (see managerText)
    ${lib.optionalString (systemdUsers != { }) ''
      ln -s ${pkgs.writeText "harmonix-user-manager.service" managerText} \
        "$out/${managerUnit}.service"
    ''}

    # see busAlias
    ${lib.optionalString busNames ''
      ln -s ${busAlias} $out/dbus.service
      ln -s ${pkgs.writeText "harmonix-unit-dbus.socket" busStubSocket} $out/dbus.socket
      ln -s ../dbus.socket "$out/${rootTarget}.wants/dbus.socket"
    ''}

    ${lib.concatMapStrings (u: ''
      ln -s ../${u} "$out/${rootTarget}.wants/${u}"
    '') (lib.filter (u: u != rootTarget) wanted)}
  '';

  # ---- the shell side ----

  # configuration name to systemd unit name, for the scripts below
  nameMap = pkgs.writeText "harmonix-systemd-names" (
    lib.concatStrings (lib.mapAttrsToList (name: unit: "${name}\t${unitOf name unit}\n") bootSide)
  );

  systemctl = lib.getExe' scfg.package "systemctl";

  # The running generation's fingerprints, seeded at boot and updated by `switch.activate`.
  # Not in /etc, which a switch rewrites before the engine reads it.
  runFingerprints = "/run/harmonix-systemd-fingerprints";

  fingerprintDir = pkgs.runCommandLocal "harmonix-systemd-fingerprints" { } (
    ''
      mkdir -p $out
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (
        name: fp: "printf '%s' ${lib.escapeShellArg fp} > $out/${name}\n"
      ) cfg.switch.fingerprints
    )
  );

  # Our units' states in the contract's terms. `--plain` drops the bullet on failed units;
  # `--all` includes stopped ones.
  stateScript =
    name: scopeArgs:
    pkgs.writeShellScript name ''
      ${systemctl} ${scopeArgs} list-units --all --plain --no-legend 'harmonix-*' 2>/dev/null |
        while read -r unit _load active sub _rest; do
          # skip this backend's internal units
          case "$unit" in
            ${rootTarget} | ${latchService} | ${managerUnit}*) continue ;;
          esac

          name=''${unit#${prefix}}
          name=''${name%.service}
          name=''${name%.target}

          case "$active" in
            active)
              # `active (exited)` is a finished oneshot
              case "$sub" in
                exited) state=done ;;
                *) state=running ;;
              esac
              ;;
            activating) state=starting ;;
            deactivating) state=stopping ;;
            inactive | failed) state=stopped ;;
            *) state=unknown ;;
          esac

          printf '%s\t%s\n' "$name" "$state"
        done
    '';

  # configuration name to unit name, for units in this generation
  lookup = ''
    unit_file() {
      ${lib.getExe' pkgs.gawk "awk"} -F'\t' -v n="$1" \
        '$1 == n { print $2; found = 1 } END { exit !found }' ${nameMap}
    }
  '';

  # for units no longer in this generation, ask systemd
  loaded = scopeArgs: ''
    loaded_file() {
      ${systemctl} ${scopeArgs} list-units --all --plain --no-legend \
        "${prefix}$1.service" "${prefix}$1.target" 2>/dev/null |
        ${lib.getExe' pkgs.gawk "awk"} '{ print $1; exit }'
    }
  '';

  # ---- the user role ----
  #
  # `systemd --user`, started by the session launcher (elogind does not start user managers).
  userDir = user: "harmonix-systemd/user/${user}";

  # A per-user unit path, set as $SYSTEMD_UNIT_PATH. It replaces the default path, so systemd's
  # own user units (`basic.target`, ...) must be listed too.
  userUnitPath = user: "/etc/${userDir user}:${scfg.package}/example/systemd/user";

  # ---- the per-user manager ----
  #
  # `systemd --user` needs a cgroup it owns, which only pid 1 can delegate. So it runs as a
  # system unit with `User=` and `Delegate=`, modelled on `user@.service`. Nothing wants it:
  # the session starts and stops it.
  managerUnit = "harmonix-user-manager@";
  managerFor = user: "${managerUnit}${user}.service";

  # Instances are named by user, not uid, because the polkit rule below matches on the name.

  # Sets $XDG_RUNTIME_DIR, which `systemd --user` requires. The uid is not known at evaluation
  # time and `%U` is 0 in a system unit, so it is looked up at runtime (already as the user).
  # `exec`, so `READY=1` comes from the main pid; a child's is ignored.
  managerExec = pkgs.writeShellScript "systemd-user-manager" ''
    XDG_RUNTIME_DIR=/run/user/$(${lib.getExe' pkgs.coreutils "id"} -u)
    export XDG_RUNTIME_DIR
    exec ${scfg.package}/lib/systemd/systemd --user
  '';

  # the unit that creates the runtime directory; the manager is ordered after it
  runtimeDirUnit = user: "user-runtime-dir--${user}";

  managerText = ''
    [Unit]
    Description=harmonix user service manager for %i

    # survive `systemctl isolate`, as user@.service does
    IgnoreOnIsolate=yes

    # the runtime directory first. Not `BindsTo=` as user@.service uses, which would stop the
    # manager when the directory unit exits.
    Requires=${prefix}${runtimeDirUnit "%i"}.service
    After=${prefix}${runtimeDirUnit "%i"}.service

    [Service]
    User=%i
    Type=notify

    # hand the cgroup to %i, with the manager already in init.scope
    Delegate=yes
    DelegateSubgroup=init.scope
    Slice=user-%i.slice

    Environment=SYSTEMD_UNIT_PATH=${userUnitPath "%i"}

    # sets $XDG_RUNTIME_DIR; see managerExec
    ExecStart=${managerExec}

    # TERM only the manager, so it stops the user's units in order
    KillMode=mixed
    TimeoutStopSec=120s

    TasksMax=infinity
    KeyringMode=inherit

    StandardOutput=${scfg.standardOutput}
    StandardError=${scfg.standardOutput}
  '';

  # The session runs `systemctl start --wait`, which blocks while the manager runs, and stops it
  # with `systemctl stop`. The stop job runs in pid 1, so it completes even if the launcher kills
  # the client after five seconds.
  managerStart = user: [
    systemctl
    "start"
    "--wait"
    (managerFor user)
  ];
  managerStop = user: [
    systemctl
    "stop"
    (managerFor user)
  ];

  userUnits =
    user: u:
    lib.mapAttrs' (
      name: unit: lib.nameValuePair (unitOf name unit) (renderUnit u.units u.log.commands name unit)
    ) u.units
    // {
      ${rootTarget} = rootText;
    };

  userUnitDir =
    user: u:
    let
      units = userUnits user u;
    in
    pkgs.runCommandLocal "harmonix-systemd-units-${user}" { } ''
      mkdir -p $out "$out/${rootTarget}.wants"

      ${lib.concatStrings (
        lib.mapAttrsToList (
          file: text: "ln -s ${pkgs.writeText "harmonix-user-unit-${user}-${file}" text} $out/${file}\n"
        ) units
      )}

      ln -s ${rootTarget} $out/default.target

      ${lib.concatMapStrings (u': ''
        ln -s ../${u'} "$out/${rootTarget}.wants/${u'}"
      '') (lib.filter (u': u' != rootTarget) (lib.attrNames units))}
    '';

  # systemctl and inspection tools only. The full package's udevadm, loginctl and
  # systemd-tmpfiles collide with eudev, elogind and nixos-compat. No journalctl: no journal.
  systemdTools = pkgs.runCommandLocal "systemd-tools" { } ''
    mkdir -p $out/bin
    for b in systemctl systemd-analyze systemd-cgls systemd-cgtop systemd-run \
             systemd-notify systemd-escape systemd-delta systemd-id128; do
      [ -e ${scfg.package}/bin/"$b" ] && ln -s ${scfg.package}/bin/"$b" $out/bin/"$b"
    done
    true
  '';

  # Reaches a user's manager through its socket in $XDG_RUNTIME_DIR. `systemctl --user -M`
  # needs machined, which harmonix does not run. The uid is looked up at runtime, as it may be
  # allocated on activation.
  userScript =
    name: user: body:
    pkgs.writeShellScript "${name}-${user}" ''
      uid=$(${lib.getExe' pkgs.coreutils "id"} -u ${lib.escapeShellArg user}) || exit 1
      export XDG_RUNTIME_DIR=/run/user/$uid
      ${body}
    '';
in
{
  imports = [
    ../harmonix-rc/initrd.nix
    (lib.mkRenamedOptionModule [ "systemd" ] [ "init" "systemd" ])
  ];

  options.init.systemd = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      example = true;
      description = ''
        Whether to boot systemd as PID 1, supervising {option}`providers.services` units.

        Only those units: harmonix keeps its own device manager, elogind, dbus, logger and
        tmpfiles.

        Sets {option}`providers.services.backend` to `systemd` by default.
      '';
    };

    standardOutput = lib.mkOption {
      type = lib.types.str;
      default = "kmsg";
      example = "null";
      description = ''
        `StandardOutput=` and `StandardError=` for generated units.

        Defaults to `kmsg` (read with `dmesg`), since there is no journald. Output is subject
        to the kernel's rate limit. Any value {manpage}`systemd.exec(5)` accepts works,
        e.g. `null` to discard.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.systemd;
      defaultText = lib.literalExpression "pkgs.systemd";
      description = ''
        The systemd package. Only `systemctl` and some inspection tools are installed from it.
      '';
    };

    userSupervisor.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      example = true;
      description = ''
        Whether a `systemd --user`, started by each user's session, supervises that user's
        units. Sets {option}`providers.services.user.backend` to `systemd` by default.

        Requires {option}`init.systemd.enable` and {option}`services.polkit.enable`.
      '';
    };

    userSupervisor.users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "alice" ];
      description = ''
        Users whose units a `systemd --user` started by their session supervises, whatever
        {option}`providers.services.user.backend` is. Sets their
        {option}`providers.services.users.<name>.backend`, which gives each a tree.

        Requires {option}`init.systemd.enable` and {option}`services.polkit.enable`.
      '';
    };
  };

  options.providers.services = {
    backend = lib.mkOption {
      type = lib.types.enum [ "systemd" ];
    };

    # it has a per-user mode: `user.implementations.systemd` below
    user.backend = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "systemd" ]);
    };
  };

  config = lib.mkMerge [
    (lib.mkIf scfg.enable {
      providers.services.backend = lib.mkDefault "systemd";
    })

    (lib.mkIf scfg.userSupervisor.enable {
      providers.services.user.backend = lib.mkDefault "systemd";
    })

    (lib.mkIf (cfg.backend == "systemd") {
      # no initrd mode of its own yet
      providers.services.initrd.backend = lib.mkDefault "harmonix-rc";

      # everything but `s6` readiness
      providers.services.supportedFeatures = {
        startTimeout = true;
        stopTimeout = true;
        timeoutKill = true;

        # ExecStopPost conventions differ enough to need their own translation.
        finish = false;
        oneshotDown = false;

        readiness = [
          "notify"
          "fork"
          "waitFor.socket"
          "waitFor.pidfile"
          "waitFor.path"
          "waitFor.check"
        ];

        user = true;
        group = true;
        path = true;
      };

      providers.services.pid1.exec = [ "${scfg.package}/lib/systemd/systemd" ];

      # Fingerprints are seeded here, at boot, not in activation, which also runs on switch.
      #
      # systemd mounts /dev/pts, /dev/shm and /sys/fs/cgroup itself. /dev/mqueue is a unit we
      # do not link, so harmonix-init mounts it.
      providers.services.initPaths = {
        ${runFingerprints}.copy = {
          from = fingerprintDir;
          writable = true;
        };

        "/sys/fs/cgroup" = null;
        "/dev/pts" = null;
        "/dev/shm" = null;
      }
      // lib.getAttrs [ "/dev/mqueue" ] (
        import ../../providers/services/init-paths.nix { inherit config; }
      );

      # Generators masked, as systemd reads them: a link to /dev/null in /etc. Each duplicates
      # something harmonix does (filesystems, swap, gettys, crypt devices) or waits on `.device`
      # units, which systemd only gets from devices its own udev rules tag. eudev tags none, so
      # an fstab entry by PARTUUID hung boot for 90s waiting for a device already there.
      environment.etc =
        lib.listToAttrs (
          map (g: lib.nameValuePair "systemd/system-generators/${g}" { source = "/dev/null"; }) [
            "systemd-fstab-generator"
            "systemd-gpt-auto-generator"
            "systemd-getty-generator"
            "systemd-cryptsetup-generator"
            "systemd-veritysetup-generator"
            "systemd-integritysetup-generator"
            "systemd-clonesetup-generator"
            "systemd-hibernate-resume-generator"
            "systemd-tpm2-generator"
            "systemd-imds-generator"
            "systemd-ssh-generator"
          ]
        )
        // {
          "systemd/system".source = unitDir;
        };

      # see busPolicy
      services.dbus.packages = lib.mkIf busNames [ busPolicy ];

      environment.systemPackages = [ systemdTools ];

      providers.services.ctl.status = toString (stateScript "systemd-status" "");

      providers.services.pid1.shutdownCommands = {
        poweroff = "${systemctl} poweroff";
        reboot = "${systemctl} reboot";
        halt = "${systemctl} halt";
      };

      providers.services.switch = {
        list = pkgs.writeShellScript "systemd-list" ''
          ${systemctl} list-units --plain --no-legend --state=active 'harmonix-*' 2>/dev/null |
            while read -r unit _rest; do
              case "$unit" in
                ${rootTarget} | ${latchService}) continue ;;
              esac

              name=''${unit#${prefix}}
              name=''${name%.service}
              name=''${name%.target}

              # A unit with no recorded fingerprint (e.g. started by hand) is still listed, as
              # `unknown`, so the engine reconciles it.
              fp=${runFingerprints}/"$name"
              if [ -e "$fp" ]; then
                printf '%s\t%s\n' "$name" "$(${lib.getExe' pkgs.coreutils "cat"} "$fp")"
              else
                printf '%s\tunknown\n' "$name"
              fi
            done
        '';

        activate = pkgs.writeShellScript "systemd-activate" ''
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH
          ${lookup}

          # activation has just replaced the unit files
          ${systemctl} daemon-reload

          while read -r name; do
            unit=$(unit_file "$name") || {
              echo "systemd-activate: no unit for $name" >&2
              continue
            }

            ${systemctl} start "$unit" || echo "start $name failed" >&2

            # record the fingerprint after starting, so a failed start is not recorded
            if [ -e ${fingerprintDir}/"$name" ]; then
              mkdir -p ${runFingerprints}
              cp -f ${fingerprintDir}/"$name" ${runFingerprints}/"$name"
            fi
          done
        '';

        # `--job-mode=ignore-requirements`: an explicit stop would otherwise also stop every
        # unit that `Requires=` it. Ordering dependencies are kept.
        deactivate = pkgs.writeShellScript "systemd-deactivate" ''
          export PATH=${lib.makeBinPath [ pkgs.coreutils ]}:$PATH
          ${loaded ""}

          while read -r name; do
            unit=$(loaded_file "$name")
            if [ -z "$unit" ]; then
              rm -f ${runFingerprints}/"$name"
              continue
            fi

            ${systemctl} stop --job-mode=ignore-requirements "$unit" ||
              echo "stop $name failed" >&2

            rm -f ${runFingerprints}/"$name"
          done

          ${systemctl} daemon-reload
        '';
      };
    })

    # systemd supervising users' trees. Only with systemd as pid 1: `systemd --user` needs the
    # /run/systemd/system marker and a cgroup delegated by pid 1.
    (lib.mkIf (systemdUsers != { }) {
      assertions = [
        {
          assertion = cfg.backend == "systemd";
          message = ''
            systemd supervises the trees of ${lib.concatStringsSep ", " (lib.attrNames systemdUsers)}, but
            providers.services.backend is "${cfg.backend}".

            `systemd --user` needs systemd as pid 1 here. Set providers.services.backend =
            "systemd" as well, or give those users another backend such as dinit, which works
            with any pid 1.
          '';
        }

        # the session asks pid 1 to start the manager unit, which polkit authorises
        {
          assertion = config.services.polkit.enable;
          message = ''
            systemd supervises the trees of ${lib.concatStringsSep ", " (lib.attrNames systemdUsers)}, which
            needs services.polkit.enable.

            Each user's manager is a system unit their session asks pid 1 to start. polkit
            authorises that, with a rule allowing each user only their own manager.
          '';
        }
      ];

      # each user may start, stop or restart only their own manager
      services.polkit.extraConfig = ''
        // harmonix: let a user start and stop their own service manager, and nothing else.
        polkit.addRule(function (action, subject) {
          if (action.id !== "org.freedesktop.systemd1.manage-units") {
            return polkit.Result.NOT_HANDLED;
          }

          var verb = action.lookup("verb");
          if (verb !== "start" && verb !== "stop" && verb !== "restart") {
            return polkit.Result.NOT_HANDLED;
          }

          var unit = action.lookup("unit");
        ${lib.concatMapStrings (user: ''
          if (unit === ${builtins.toJSON (managerFor user)}
              && subject.user === ${builtins.toJSON user}) {
            return polkit.Result.YES;
          }
        '') (lib.attrNames systemdUsers)}
          return polkit.Result.NOT_HANDLED;
        });
      '';

      environment.etc = lib.concatMapAttrs (user: u: {
        "${userDir user}".source = userUnitDir user u;
      }) systemdUsers;

      environment.systemPackages = [
        systemdTools
        polkitActions
      ];

      # /run/user/<uid>, which `systemd --user` needs. elogind usually creates it via PAM; this
      # covers sessions that skip PAM. Idempotent.
      providers.services.units = lib.mapAttrs' (
        user: _:
        lib.nameValuePair (runtimeDirUnit user) {
          description = "runtime directory for ${user}";
          requires = [ "tmpfiles-setup" ];
          type.oneshot.command = pkgs.writeShellScript "user-runtime-dir-${user}" ''
            uid=$(${lib.getExe' pkgs.coreutils "id"} -u ${lib.escapeShellArg user}) || exit 1
            ${lib.getExe' pkgs.coreutils "mkdir"} -p /run/user/"$uid"
            ${lib.getExe' pkgs.coreutils "chown"} ${lib.escapeShellArg user} /run/user/"$uid"
            ${lib.getExe' pkgs.coreutils "chmod"} 0700 /run/user/"$uid"
          '';
        }
      ) systemdUsers;
    })

    {
      providers.services.user.implementations.systemd = {
        # see managerStart
        supervisor.command = managerStart;
        supervisor.stop = managerStop;

        # maps the configuration's unit name to systemd's
        ctl =
          user:
          toString (
            userScript "systemd-user-ctl" user ''
              ${loaded "--user"}

              unit=$(loaded_file "$2")
              [ -n "$unit" ] || unit="${prefix}$2.service"
              exec ${systemctl} --user "$1" "$unit"
            ''
          );

        status =
          user:
          toString (
            userScript "systemd-user-status" user ''
              exec ${stateScript "systemd-user-state" "--user"}
            ''
          );
      };

      providers.services.users = lib.genAttrs scfg.userSupervisor.users (_: {
        backend = lib.mkDefault "systemd";
      });
    }
  ];
}
