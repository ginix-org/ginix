{
  config,
  pkgs,
  lib,
  ...
}:
let
  buildEtc =
    pkgs.runCommandLocal "etc"
      {
        # This is needed for the systemd module
        passthru.targets = map (x: x.target) etc';
      }
      /* sh */ ''
        makeEtcEntry() {
          src="$1"
          target="$2"
          mode="$3"
          user="$4"
          group="$5"

          if echo "$src" | grep -q "*"; then
            # If the source name contains '*', perform globbing.
            mkdir -p "$out/etc/$target"
            for fn in $src; do
                ln -s "$fn" "$out/etc/$target/"
            done
          else

            mkdir -p "$out/etc/$(dirname "$target")"
            if ! [ -e "$out/etc/$target" ]; then
              ln -s "$src" "$out/etc/$target"
            else
              echo "duplicate entry $target -> $src"
              if [ "$(readlink "$out/etc/$target")" != "$src" ]; then
                echo "mismatched duplicate entry $(readlink "$out/etc/$target") <-> $src"
                ret=1

                continue
              fi
            fi

            if [ "$mode" != "symlink" ]; then
              echo "$mode" > "$out/etc/$target.mode"
              echo "$user" > "$out/etc/$target.uid"
              echo "$group" > "$out/etc/$target.gid"
            fi
          fi
        }

        mkdir -p "$out/etc"
        ${lib.concatMapStringsSep "\n" (
          etcEntry:
          lib.escapeShellArgs [
            "makeEtcEntry"
            # Force local source paths to be added to the store
            "${etcEntry.source}"
            etcEntry.target
            etcEntry.mode
            etcEntry.user
            etcEntry.group
          ]
        ) etc'}
      '';

  etc' = lib.filter (f: f.enable) (lib.attrValues config.environment.etc);

  # Selective projection, not the whole farm: the farm's buildCommand
  # references unit commands, so a whole-farm projection cycles at eval
  # through the unit it would be bound into. Callers name plain entries
  # with no unit in their ancestry. `base` adds the entries almost every
  # daemon needs, plus the live passwd/group through PID 1's root:
  # userborn rewrites them atomically and their uids can be dynamic, so
  # neither a snapshot nor a /run symlink works.
  buildProjection =
    {
      entries ? [ ],
      entryPrefixes ? [ ],
      links ? { },
      base ? false,
      baseOptional ? { },
    }:
    let
      byTarget = lib.listToAttrs (map (e: lib.nameValuePair e.target e) etc');
      entryOf =
        name:
        byTarget.${name}
          or (throw "system.build.etcProjection: no enabled environment.etc entry with target ${name}");
      present = name: byTarget ? ${name};

      coreBase = [
        "nsswitch.conf"
        "os-release"
        "hostname"
        "hosts"
        "services"
        "protocols"
        "netgroup"
        "host.conf"
      ];
      optionalBase = {
        hostid = "hostid";
        rpc = "rpc";
        localtime = "localtime";
        caBundle = "ssl/certs/ca-certificates.crt";
      };

      # enabled farm entries under the given target prefixes (drop-ins etc.)
      prefixEntries = lib.concatMap (
        prefix: map (e: e.target) (lib.filter (e: lib.hasPrefix prefix e.target) etc')
      ) entryPrefixes;

      allEntries =
        let
          raw =
            entries
            ++ prefixEntries
            ++ lib.optionals base coreBase
            ++ lib.mapAttrsToList (k: _: optionalBase.${k}) (
              lib.filterAttrs (
                k: v:
                if !(optionalBase ? ${k}) then
                  throw "system.build.etcProjection: unknown baseOptional key ${k} (valid: ${lib.concatStringsSep ", " (lib.attrNames optionalBase)})"
                else
                  v && present optionalBase.${k}
              ) baseOptional
            );
          names = raw ++ lib.attrNames links;
          dup = lib.filter (n: lib.count (x: x == n) names > 1) (lib.unique names);
        in
        if dup != [ ] then
          throw "system.build.etcProjection: duplicate targets: ${lib.concatStringsSep ", " dup}"
        else
          raw;

      # refuse to write through a directory an earlier line symlinked (the
      # builder is unsandboxed; the store must not be writable through it)
      guardLines =
        target:
        let
          parts = lib.splitString "/" target;
          ancestors = lib.imap0 (i: _: lib.concatStringsSep "/" (lib.take (i + 1) parts)) (lib.init parts);
        in
        lib.concatMapStringsSep "\n" (
          a:
          "[ ! -L \"$out/${a}\" ] || { echo \"etcProjection: refusing to write through symlinked directory ${a} for ${target}\"; exit 1; }"
        ) ancestors;

      linkLine =
        target: source:
        lib.concatStringsSep "\n" [
          (guardLines target)
          "mkdir -p \"$out/${builtins.dirOf target}\""
          "ln -sfn ${lib.escapeShellArg source} \"$out/${target}\""
        ];

      entryLines =
        name:
        let
          e = entryOf name;
          source = toString e.source;
          copyMode =
            if builtins.match "[0-7]+" e.mode == null then
              throw "system.build.etcProjection: copy-mode entry ${name} has non-numeric mode ${e.mode}"
            else
              e.mode;
        in
        if lib.hasInfix "*" source then
          lib.concatStringsSep "\n" [
            (guardLines e.target)
            "mkdir -p \"$out/${e.target}\""
            "matched=0"
            "for fn in ${source}; do [ -e \"$fn\" ] || continue; matched=1; ln -sfn \"$fn\" \"$out/${e.target}/\"; done"
            "[ \"$matched\" = 1 ] || { echo \"etcProjection: entry ${name} matched nothing (${source})\"; exit 1; }"
          ]
        else if
          lib.elem e.mode [
            "symlink"
            "direct-symlink"
          ]
        then
          linkLine e.target e.source
        else
          lib.concatStringsSep "\n" [
            (guardLines e.target)
            "test -f ${lib.escapeShellArg e.source} || { echo \"etcProjection: copy-mode entry ${name} source is not a file\"; exit 1; }"
            "mkdir -p \"$out/${builtins.dirOf e.target}\""
            "install -m ${copyMode} ${lib.escapeShellArg e.source} \"$out/${e.target}\""
          ];

      # live files; a caller's own `links` entry for the same target wins.
      # passwd/group through PID 1's root (see above); resolv.conf and
      # machine-id at their live paths, readable after a daemon drops
      # privileges (the /proc/1/root traversal is not). shadow/gshadow are
      # deliberately absent: no projected daemon needs password hashes
      baseLinks = lib.optionalAttrs base {
        passwd = "/proc/1/root/etc/passwd";
        group = "/proc/1/root/etc/group";
        "resolv.conf" = "/run/resolvconf/resolv.conf";
        "machine-id" = "/var/lib/dbus/machine-id";
      };
    in
    pkgs.runCommandLocal "etc-projection" { } ''
      mkdir -p $out
      ${lib.concatStringsSep "\n" (
        map entryLines allEntries ++ lib.mapAttrsToList linkLine (baseLinks // links)
      )}
    '';
in
{
  options.environment.etc = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        {
          name,
          config,
          options,
          ...
        }:
        {
          options = {
            enable = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Whether this /etc file should be generated.  This
                option allows specific /etc files to be disabled.
              '';
            };

            target = lib.mkOption {
              type = lib.types.str;
              description = ''
                Name of symlink (relative to
                {file}`/etc`).  Defaults to the attribute
                name.
              '';
            };

            text = lib.mkOption {
              type = with lib.types; nullOr lines;
              default = null;
              description = "Text of the file.";
            };

            source = lib.mkOption {
              type = lib.types.path;
              description = "Path of the source file.";
            };

            mode = lib.mkOption {
              type = lib.types.str;
              default = "symlink";
              example = "0600";
              description = ''
                If set to something else than `symlink`,
                the file is copied instead of symlinked, with the given
                file mode.
              '';
            };

            uid = lib.mkOption {
              type = lib.types.int;
              default = 0;
              description = ''
                UID of created file. Only takes effect when the file is
                copied (that is, the mode is not 'symlink').
              '';
            };

            gid = lib.mkOption {
              type = lib.types.int;
              default = 0;
              description = ''
                GID of created file. Only takes effect when the file is
                copied (that is, the mode is not 'symlink').
              '';
            };

            user = lib.mkOption {
              type = lib.types.str;
              default = "+${toString config.uid}";
              description = ''
                User name of created file.
                Only takes effect when the file is copied (that is, the mode is not 'symlink').
                Changing this option takes precedence over `uid`.
              '';
            };

            group = lib.mkOption {
              type = lib.types.str;
              default = "+${toString config.gid}";
              description = ''
                Group name of created file.
                Only takes effect when the file is copied (that is, the mode is not 'symlink').
                Changing this option takes precedence over `gid`.
              '';
            };

          };

          config = {
            target = lib.mkDefault name;
            source = lib.mkIf (config.text != null) (
              let
                name' = "etc-" + lib.replaceStrings [ "/" ] [ "-" ] name;
              in
              lib.mkDerivedConfig options.text (pkgs.writeText name')
            );
          };
        }
      )
    );
    default = { };
    example = lib.literalExpression ''
      { example-configuration-file =
          { source = "/nix/store/.../etc/dir/file.conf.example";
            mode = "0440";
          };
        "default/useradd".text = "GROUP=100 ...";
      }
    '';
    description = ''
      Set of files that have to be linked in {file}`/etc`.
    '';
  };

  options.system.build.etcProjection = lib.mkOption {
    type = lib.types.functionTo lib.types.package;
    internal = true;
    readOnly = true;
    default = buildProjection;
    description = ''
      Build a selective per-service `/etc` projection for `type.*.etc`. The
      derivation's root is the `/etc` directory itself.

      `entries` names enabled {option}`environment.etc` targets and
      `entryPrefixes` expands to every enabled target under each prefix;
      symlink-mode entries are linked, copy-mode entries copied with
      their numeric mode. `links` adds symlinks verbatim (live files
      belong there, pointing out to `/run`). `base` adds the common
      NSS/identity files plus live `passwd`/`group`/`resolv.conf`/
      `machine-id`; `baseOptional` adds present-only farm entries by key
      (hostid, rpc, localtime, caBundle).
    '';
  };

  config = {
    assertions = [
      {
        assertion = config.system.activation.enable;
        message = "this etc implementation requires an activatable system";
      }
    ];

    # TODO: create an alternative implementation with... https://github.com/Gerg-L/linker
    system.activation.scripts.etc = lib.stringAfter [ "users" ] ''
      echo "setting up /etc..."
      ${lib.getExe config.programs.sh.package} ${./setup-etc.sh} ${buildEtc}/etc
    '';
  };
}
