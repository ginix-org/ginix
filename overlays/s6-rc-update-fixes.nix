# s6-rc-update fixes, written for harmonix against s6-rc 0.7.0.0
#
# Two behaviours of stock s6-rc-update are wrong for a live switch:
#
# - it restarts every still-up service that acquires a dependency on a
#   service new in the incoming database, so adding a unit early in the
#   graph bounces everything that requires it (see the comment in
#   modules/init/s6-rc/default.nix);
# - it keeps the bijective-conversion promise when a longrun's producer
#   zeroness flips, so no fdholder pipe is created for a consumer that
#   gains its first producer, and the old pipe is never deleted when a
#   consumer loses its last one.
#
# The patches are append-only, so this composes with other overlays
# that override s6-rc for unrelated reasons (cross-building, e.g.
# -pthread on FreeBSD - they touch build inputs, not sources). The
# guard keeps a second application of this overlay a no-op rather
# than a patch failure. They will need rebasing on nixpkgs bumps;
# tests/providers/services-s6rc.nix exercises the result.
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
        missing = builtins.filter (
          p: !(builtins.elem (builtins.baseNameOf (toString p)) have)
        ) fixes;
      in
      (old.patches or [ ]) ++ missing;
  });
}
