# Encrypted and plain swap devices, as providers.services units.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  # Random-encrypted swap gets a fresh /dev/mapper device and key every boot, so it is set up
  # by a unit. These filters repeat default.nix's.
  isEncryptedSwap = sw: sw.randomEncryption.enable;
  encryptedSwapDevices = lib.filter isEncryptedSwap config.swapDevices;
  plainSwapDevices = lib.filter (sw: !isEncryptedSwap sw) config.swapDevices;

  sanitizeName = s: lib.replaceStrings [ "/" " " ] [ "-" "-" ] (lib.removePrefix "/" s);

  makeEncryptedSwapTask =
    sw:
    let
      name = "cryptswap-${sanitizeName sw.device}";
    in
    {
      inherit name;
      value =
        let
          re = sw.randomEncryption;
          options =
            sw.options
            ++ lib.optional (sw.priority != null) "pri=${toString sw.priority}"
            ++ lib.optional (sw.discardPolicy != null) (
              if sw.discardPolicy == "both" then "discard" else "discard=${sw.discardPolicy}"
            );
        in
        {
          description = "Encrypted swap device on ${sw.device}";

          # after the device manager has made the device node
          requires = config.providers.devices.lib.upTo "settled";

          type.oneshot.command = toString (
            pkgs.writeShellScript name ''
              set -eu
              ${pkgs.cryptsetup}/bin/cryptsetup plainOpen \
                -c ${lib.escapeShellArg re.cipher} \
                -s ${toString re.keySize} \
                ${lib.optionalString (re.sectorSize != 0) "--sector-size ${toString re.sectorSize}"} \
                ${lib.optionalString re.allowDiscards "--allow-discards"} \
                -d ${lib.escapeShellArg re.source} \
                ${lib.escapeShellArg sw.device} ${lib.escapeShellArg name}
              ${pkgs.util-linuxMinimal}/bin/mkswap /dev/mapper/${name}
              ${pkgs.util-linuxMinimal}/bin/swapon -o ${lib.escapeShellArg (lib.concatStringsSep "," options)} /dev/mapper/${name}
            ''
          );
        };
    };
in
{
  config = {
    providers.services.units = lib.mkMerge [
      (lib.listToAttrs (lib.map makeEncryptedSwapTask encryptedSwapDevices))

      # Plain swap devices, enabled by `swapon -a` (`mount -a` does not), after the filesystems
      # holding them are mounted. A separate unit, so a failure does not hold other units.
      (lib.mkIf (plainSwapDevices != [ ]) {
        swap = {
          description = "swap devices from fstab";
          requires = config.providers.services.lib.present [ "mount-filesystems" ];
          # tolerant: a swapfile that cannot be enabled is reported but does not stop the boot
          type.oneshot.command = toString (
            pkgs.writeShellScript "swapon-fstab" ''
              if ! ${pkgs.util-linuxMinimal}/bin/swapon -a -T ${config.system.build.fstabFile}; then
                echo "swap: swapon -a failed; continuing without the fstab swap devices" >&2
              fi
            ''
          );
        };
      })
    ];
  };
}
