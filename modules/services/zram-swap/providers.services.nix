# services.zram-swap as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.services.zram-swap;
in
{
  config = lib.mkIfKernel config "services.zram-swap" [ "linux" ] {
    providers.services.units.zram-swap = {
      description = "zram swap (${toString cfg.memoryPercent}% RAM, ${cfg.algorithm})";

      # early, so nothing; zramctl loads the module itself
      requires = [ ];

      path = [
        pkgs.coreutils
        pkgs.util-linux
        pkgs.gnugrep
        pkgs.gawk
      ];

      type.oneshot.command = pkgs.writeShellScript "zram-swap" ''
        set -eu
        grep -q zram /proc/swaps && exit 0
        mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
        dev=$(zramctl --find --size "$((mem_kb * ${toString cfg.memoryPercent} / 100))K" --algorithm ${cfg.algorithm})
        mkswap "$dev" >/dev/null
        swapon -p ${toString cfg.priority} "$dev"
      '';
    };
  };
}
