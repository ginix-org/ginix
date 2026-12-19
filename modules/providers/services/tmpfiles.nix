# Volatile files and directories, created early in boot by the `tmpfiles-setup` unit.
#
# Rules are compiled into shell commands at build time, so no backend needs a tmpfiles.d parser.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.providers.services;

  # Options shared by the rule kinds that take them.
  mode = lib.mkOption {
    type = with lib.types; nullOr str;
    default = null;
    example = "0755";
    description = ''
      Access mode, in {manpage}`chmod(1)` syntax. `null` leaves it unchanged, or uses the umask
      for a new path.
    '';
  };

  user = lib.mkOption {
    type = with lib.types; nullOr str;
    default = null;
    description = ''
      Owning user, by name or numeric id. `null` leaves it unchanged (root for a new path).
    '';
  };

  group = lib.mkOption {
    type = with lib.types; nullOr str;
    default = null;
    description = "Owning group, by name or numeric id. `null` leaves it alone.";
  };

  recursive = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      Whether the rule applies to everything beneath the path. Without it, `remove` refuses a
      non-empty directory.
    '';
  };

  ruleType = lib.types.submodule {
    options = {
      path = lib.mkOption {
        type = lib.types.str;
        description = ''
          The absolute path the rule applies to.

          Taken literally, except in a `remove` rule, where it is a shell glob. A glob that
          matches nothing is not an error.
        '';
      };

      type = lib.mkOption {
        description = ''
          What the rule does.

          - `directory`, `file`: create the path if it does not exist.
          - `symlink`: point the path at {option}`argument`.
          - `permissions`: change an existing path. Creates nothing.
          - `remove`: delete the path, which may be a glob.

          A kind with no settings can be a string: `type = "remove"`.
        '';
        type = lib.types.coercedTo lib.types.str (kind: { ${kind} = { }; }) (
          lib.types.attrTag {
            directory = lib.mkOption {
              description = "Create the path as a directory if it is not there yet.";
              type = lib.types.submodule { options = { inherit mode user group; }; };
            };

            file = lib.mkOption {
              description = "Create the path as a file if it is not there yet.";
              type = lib.types.submodule {
                options = {
                  inherit mode user group;
                  argument = lib.mkOption {
                    type = with lib.types; nullOr str;
                    default = null;
                    description = ''
                      Initial contents. `null` creates an empty file.
                    '';
                  };
                };
              };
            };

            symlink = lib.mkOption {
              description = "Point the path at {option}`argument` as a symlink.";
              type = lib.types.submodule {
                options.argument = lib.mkOption {
                  type = lib.types.str;
                  description = "The link's target.";
                };
              };
            };

            permissions = lib.mkOption {
              description = ''
                Change ownership and/or mode on a path which already exists; creates nothing.
              '';
              type = lib.types.submodule {
                options = {
                  inherit
                    mode
                    user
                    group
                    recursive
                    ;
                };
              };
            };

            remove = lib.mkOption {
              description = "Delete the path.";
              type = lib.types.submodule { options = { inherit recursive; }; };
            };
          }
        );
      };
    };
  };

  kindOf = rule: lib.head (lib.attrNames rule.type);
  variantOf = rule: rule.type.${kindOf rule};

  arg = lib.escapeShellArg;

  # a rule as shell commands
  lower =
    rule:
    let
      v = variantOf rule;
      owner = lib.optionalString (v.user or null != null) "-o ${arg v.user}";
      grp = lib.optionalString (v.group or null != null) "-g ${arg v.group}";
      mode = lib.optionalString (v.mode or null != null) "-m ${arg v.mode}";
      path = arg rule.path;
    in
    {
      # `install -d` is mkdir, chmod and chown in one, and is idempotent
      directory = "install -d ${mode} ${owner} ${grp} ${path}";

      # never truncates an existing file
      file = ''
        if [ ! -e ${path} ]; then
          install -D ${mode} ${owner} ${grp} /dev/null ${path}
          ${lib.optionalString (v.argument != null) "printf '%s' ${arg v.argument} > ${path}"}
        fi
      '';

      # `ln -sfn` onto a real directory creates the link inside it, so that case fails. The
      # directory is not removed, as it may hold state. A symlink to a directory is replaced.
      symlink = ''
        if [ -d ${path} ] && [ ! -L ${path} ]; then
          echo "${rule.path} is a directory where a symlink belongs; refusing to link inside it" >&2
          exit 1
        fi

        ln -sfn ${arg v.argument} ${path}
      '';

      # a missing path is not an error
      permissions =
        let
          r = lib.optionalString v.recursive "-R ";
        in
        ''
          if [ -e ${path} ]; then
            ${lib.optionalString (v.mode != null) "chmod ${r}${arg v.mode} ${path}"}
            ${lib.optionalString (v.user != null) "chown ${r}${arg v.user} ${path}"}
            ${lib.optionalString (v.group != null) "chgrp ${r}${arg v.group} ${path}"}
          fi
        '';

      # unquoted so the shell expands the glob. An unmatched glob fails the -e check.
      remove = ''
        # a path without a glob loops once
        # shellcheck disable=SC2043
        for candidate in ${rule.path}; do
          if [ -e "$candidate" ]; then
            rm -${lib.optionalString v.recursive "r"}f -- "$candidate"
          fi
        done
      '';
    }
    .${kindOf rule};
in
{
  options.providers.services.tmpfiles.rules = lib.mkOption {
    type = lib.types.listOf ruleType;
    default = [ ];

    example = lib.literalExpression ''
      [
        {
          path = "/run/postgresql";
          type.directory = {
            mode = "0755";
            user = "postgres";
            group = "postgres";
          };
        }
      ]
    '';

    description = ''
      Volatile files and directories to create during early boot, by the `tmpfiles-setup`
      unit. A unit that needs them lists `tmpfiles-setup` in its `requires`.
    '';
  };

  config = {
    providers.services.units.tmpfiles-setup = {
      description = "create volatile files and directories";

      # A failed rule is reported, not fatal: most daemons wait on this unit.
      type.oneshot.command = pkgs.writeShellScript "tmpfiles-setup" ''
        export PATH=${lib.makeBinPath [ config.programs.coreutils.package ]}:$PATH

        # Each rule is logged before it runs, so a hung rule is the last line.
        log=/run/tmpfiles-setup.log
        : > "$log"

        failed=0

        ${lib.concatMapStringsSep "\n" (rule: ''
          echo "${kindOf rule} ${rule.path}" >> "$log"
          if ! (
            ${lower rule}
          ); then
            # report what is at the path; usually the wrong kind of file
            found=$(stat -Lc %F ${arg rule.path} 2>/dev/null ||
                    stat -c "broken %F" ${arg rule.path} 2>/dev/null ||
                    echo "nothing")
            echo "  FAILED: ${kindOf rule} rule for ${rule.path} (found: $found)" | tee -a "$log" >&2
            failed=$((failed + 1))
          fi
        '') cfg.tmpfiles.rules}

        echo "done: ${toString (lib.length cfg.tmpfiles.rules)} rules, $failed failed" >> "$log"

        if [ "$failed" -gt 0 ]; then
          echo "tmpfiles-setup: $failed of ${toString (lib.length cfg.tmpfiles.rules)} rules failed, see $log" >&2
        fi
      '';

      # After the mounts, so files land on the real /var. `present` because a backend may
      # mount them itself and disable `mount-filesystems`.
      requires = cfg.lib.present [ "mount-filesystems" ];
    };
  };
}
