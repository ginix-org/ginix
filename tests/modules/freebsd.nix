# Every module that lists freebsd in `lib.mkIfKernel`, enabled on its own on a FreeBSD system.
# Evaluation only: what it adds must need nothing nixpkgs has no FreeBSD package for.
{ lib, pkgs }:
let
  modules = import ../../modules;

  # not `allowUnsupportedSystem`: refusing those packages is the point
  freebsd =
    (import pkgs.path {
      inherit (pkgs.stdenv.hostPlatform) system;
      config.allowUnfree = true;
    }).pkgsCross.x86_64-freebsd;

  # what a module needs told before it can be enabled
  settings = {
    "services.postgresql".services.postgresql.package = freebsd.postgresql;
    "services.sissylog".services.s6-socklog.enable = true;
  };

  evalWith =
    module:
    ((import ../../modules/lib/extend.nix lib).evalModules {
      specialArgs = { inherit modules; };
      modules = lib.attrValues modules ++ [
        {
          nixpkgs.pkgs = freebsd;
          networking.hostName = "machine";
          dinit.enable = true;
          boot.kernel.enable = false;
          boot.initrd.enable = false;
          boot.bootspec.enable = false;
          fileSystems."/" = {
            device = "/dev/ada0p2";
            fsType = "ext4";
          };
        }
        module
      ];
    }).config;

  bare = evalWith { };

  supported = lib.filter (lib.hasInfix ".") (
    lib.attrNames (lib.filterAttrs (_: lib.elem "freebsd") bare.system.supportedKernels)
  );

  check =
    name:
    let
      system = evalWith {
        imports = [
          (lib.setAttrByPath (lib.splitString "." name ++ [ "enable" ]) true)
          (settings.${name} or { })
        ];
      };

      # what enabling it adds
      new = get: removeAttrs (get system) (lib.attrNames (get bare));

      units = lib.mapAttrsToList (
        _: unit:
        [ (toString (unit.type.service.command or unit.type.oneshot.command or "")) ]
        ++ map toString unit.path
      ) (new (c: c.providers.services.units));

      etc = lib.mapAttrsToList (_: file: toString file.source) (
        lib.filterAttrs (_: file: file.enable) (new (c: c.environment.etc))
      );

      packages = map toString (
        lib.subtractLists bare.environment.systemPackages system.environment.systemPackages
      );

      failed = map (a: a.message) (lib.filter (a: !a.assertion) system.assertions);
    in
    lib.nameValuePair name (
      pkgs.runCommand "check-freebsd-${name}" { } (
        lib.deepSeq [ units etc packages ] (
          if failed == [ ] then
            "touch $out"
          else
            ''
              echo ${lib.escapeShellArg (lib.concatStringsSep "\n" failed)} >&2
              exit 1
            ''
        )
      )
    );
in
lib.recurseIntoAttrs (lib.listToAttrs (map check supported))
