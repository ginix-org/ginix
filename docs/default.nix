let
  inherit (pkgs) lib;

  sources = import ../lon.nix;
  pkgs = import sources.nixpkgs { };
  modules = import ../modules;

  repoUrl = "https://github.com/finix-community/finix";

  eval = (import ../modules/lib/extend.nix lib).evalModules {
    class = "nixos";
    specialArgs = { inherit modules; };
    modules = [
      {
        imports = builtins.attrValues modules;
        nixpkgs.pkgs = pkgs;
      }
    ];
  };

  # A declaration is a path, or { file, line, column } when the module
  # system knows the position.
  declarationToLink =
    decl:
    let
      file = toString (decl.file or decl);
      line = decl.line or null;
      rel = lib.removePrefix (toString ../modules) file;
    in
    if lib.hasPrefix (toString ../modules) file then
      {
        name = "<finix/modules${rel}>";
        url = "${repoUrl}/blob/main/modules${rel}" + lib.optionalString (line != null) "#L${toString line}";
        inherit line;
      }
    else
      {
        name = file;
        url = null;
        inherit line;
      };

  optionsTree = import ./generator/options-tree.nix {
    inherit lib declarationToLink;
    inherit (eval) options;
  };

  optionsTreeJSON = pkgs.writeText "finix-options-tree.json" (builtins.toJSON optionsTree);

  python = pkgs.python3.withPackages (ps: [
    ps.markdown-it-py
    ps.mdit-py-plugins
    ps.pygments
  ]);
in
pkgs.runCommandLocal "finix-documentation"
  {
    nativeBuildInputs = [ python ];
    passthru = { inherit optionsTreeJSON; };
  }
  ''
    python ${./generator/render.py} \
      --tree ${optionsTreeJSON} \
      --manual-dir ${./manual} \
      --manpage-urls ${./manpage-urls.json} \
      --static-dir ${./generator/static} \
      --logo ${../assets/finix-logo.svg} \
      --repo-url ${repoUrl} \
      --out "$out"
  ''
