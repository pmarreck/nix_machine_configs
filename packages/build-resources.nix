{ pkgs, lib ? pkgs.lib }:
let
	deps = [ pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.jq pkgs.luajit pkgs.systemd pkgs.util-linux pkgs.libnotify ];
	nixTelemetry = pkgs.writeText "build-budget-nix-telemetry.lua" (builtins.readFile ../scripts/build-budget-nix-telemetry.lua);
	telemetrySummary = pkgs.writeText "build-budget-telemetry-summary.lua" (builtins.readFile ../scripts/build-budget-telemetry-summary);
	wrap = name: pkgs.writeShellScriptBin name ''
		export PATH="${lib.makeBinPath deps}:$PATH"
		${lib.optionalString (name == "build-budget") (builtins.readFile ../scripts/admission_priority.bash)}
		${lib.optionalString (name == "build-budget") (builtins.readFile ../scripts/admission_drain.bash)}
		${lib.optionalString (name == "build-budget") "export BUILD_BUDGET_RM=\"${pkgs.coreutils}/bin/rm\"\nexport BUILD_BUDGET_NIX_TELEMETRY=\"${nixTelemetry}\"\n"}${builtins.readFile (../scripts + "/${name}")}
	'';
	summaryBin = pkgs.writeShellScriptBin "build-budget-telemetry-summary" ''
		exec "${pkgs.luajit}/bin/luajit" "${telemetrySummary}" "$@"
	'';
in pkgs.symlinkJoin {
	name = "build-resources-1.0";
	paths = [ (wrap "build-budget") (wrap "build-oom-watch") summaryBin ];
}
