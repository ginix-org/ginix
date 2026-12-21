# s6-rc 0.7.0.0 fixes for live switches (patch headers give the why):
# no restart propagation for deps that are not up - the caller must
# bring them up - and fdholder pipes follow producer/consumer flips.
# Append-only with a basename guard so overlay composition and
# reapplication are no-ops, not patch failures. Rebase on nixpkgs
# bumps; tests/providers/core/s6rc-update.nix tests this.
final: prev:
let
  fixes = [
    ../pkgs/s6-rc/0001-no-restart-on-new-dependency.patch
    ../pkgs/s6-rc/0002-pipe-topology-change.patch
  ];
in
{
  s6-rc = prev.s6-rc.overrideAttrs (old: {
    patches =
      let
        have = map (p: builtins.baseNameOf (toString p)) (old.patches or [ ]);
        missing = builtins.filter (p: !(builtins.elem (builtins.baseNameOf (toString p)) have)) fixes;
      in
      (old.patches or [ ]) ++ missing;
  });
}
