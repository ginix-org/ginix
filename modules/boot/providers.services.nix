# Makes the nix store read-only, as a providers.services unit.
{
  config,
  pkgs,
  lib,
  ...
}:
{
  config = {
    providers.services.units.remount-nix-store = {
      description = "remount the nix store in read only mode";

      # no requires: the initrd already mounted the store

      type.oneshot.command = pkgs.writeShellScript "remount-nix-store" ''
        export PATH=${
          lib.makeBinPath [
            config.programs.coreutils.package
            pkgs.util-linux
          ]
        }:$PATH

        # Make /nix/store a read-only bind mount to enforce immutability of
        # the Nix store.  Note that we can't use "chown root:nixbld" here
        # because users/groups might not exist yet.
        # Silence chown/chmod to fail gracefully on a readonly filesystem
        # like squashfs.
        chown -f 0:30000 /nix/store
        chmod -f 1775 /nix/store

        options="$(findmnt --noheadings --output OPTIONS /nix/store 2>/dev/null | tr '\n' , || true)"
        case ",$options," in
          *,ro,*) ;;
          *)
            # not under `set -e`: a store that cannot be made read-only should not stop the boot
            if ! mount --bind /nix/store /nix/store || ! mount -o remount,ro,bind /nix/store; then
              echo "remount-nix-store: could not make /nix/store read-only; continuing" >&2
            fi
            ;;
        esac
      '';
    };
  };
}
