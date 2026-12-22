{ config, pkgs, ... }:
let
	operator = config.services.unix-mail-redux.owner;
	prunePkg = pkgs.callPackage ../packages/nix-eval-cache-prune.nix { };
in
{
	# Install the size-capped LRU Nix eval-cache evictor for the operator and run
	# it daily in the background so ~/.cache/nix/eval-cache-v6 stays bounded
	# without evicting entries based purely on staleness when under budget.
	users.users.${operator}.packages = [ prunePkg ];

	systemd.user.services.nix-eval-cache-prune = {
		description = "Size-capped LRU eviction for Nix flake evaluation cache";
		unitConfig = {
			ConditionUser = operator;
		};
		serviceConfig = {
			Type = "oneshot";
			ExecStart = "${pkgs.util-linux}/bin/flock -n -E 0 %t/nix-eval-cache-prune.lock ${prunePkg}/bin/nix-eval-cache-prune --max-mib 256 --max-entries 2000 --min-idle-sec 600";
			UMask = "0077";
			Nice = 19;
			IOSchedulingClass = "idle";
			TimeoutStartSec = "60min";
			NoNewPrivileges = true;
			PrivateTmp = true;
		};
	};

	systemd.user.timers.nix-eval-cache-prune = {
		description = "Daily size-capped LRU eviction for Nix flake evaluation cache";
		wantedBy = [ "timers.target" ];
		unitConfig = {
			ConditionUser = operator;
		};
		timerConfig = {
			OnCalendar = "daily";
			Persistent = true;
			RandomizedDelaySec = "30m";
			Unit = "nix-eval-cache-prune.service";
		};
	};
}
