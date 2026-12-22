{ pkgs }:
let
	luajitLfs = pkgs.luajit.withPackages (ps: [ ps.luafilesystem ]);
	script = pkgs.writeText "nix-eval-cache-prune.lua" (builtins.readFile ../scripts/nix-eval-cache-prune.lua);
in
pkgs.writeShellScriptBin "nix-eval-cache-prune" ''
	exec "${luajitLfs}/bin/luajit" "${script}" "$@"
''
