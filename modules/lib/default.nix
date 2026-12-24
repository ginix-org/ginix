{ lib, ... }:
{
  imports = [ ./commands.nix ];

  _module.args.utils = import ./utils.nix { inherit lib; };
}
