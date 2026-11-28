{
  description = "Peter's NixOS systems";

  inputs = {
    # Thelio's base system and every host's explicit `unstable` scope. `nix flake
    # update` advances it without forcing Framework's desktop base to compile.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # The `stable` scope (and Framework/Tiki base) — follows the nixos-26.05 CHANNEL
    # branch, which only advances after Hydra has built and cached a commit, so
    # `nix flake update` (i.e. `ixnay reify --upgrade`) rolls it without local
    # mass rebuilds. Never use release-26.05: its tip is usually not cached yet.
    # Supersedes the old in-config tarball pin
    # (rev 721be2608f425037939026ef94839680fe67b9a4). Swap to a rev pin here for
    # full determinism if a rolling stable ever proves too lively.
    nixpkgs-2605.url = "github:NixOS/nixpkgs/nixos-26.05";

    # A narrow fallback for packages whose current release build has not reached
    # cache.nixos.org yet. Keep Framework's base on 26.05.
    nixpkgs-2511.url = "github:NixOS/nixpkgs/release-25.11";

    nixos-hardware = {
      url = "github:NixOS/nixos-hardware";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Keep the WSL integration on the same release series as the NixOS host.
    nixos-wsl = {
      url = "github:nix-community/NixOS-WSL/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs-2605";
    };

    # Peter's Ollama fork enables parallel embedding runners.
    #
    # Referenced by URL, NOT as a `path:` input. It was previously
    # `path:/home/pmarreck/Code/ollama` — "intentionally local until its upstream
    # push" — but that push did not happen, so every OTHER machine's
    # `nix flake update` died with "path does not exist" and no CI could evaluate
    # this flake at all. bin/check-flake-portability now refuses that shape.
    # To adopt a later fork revision: `nix flake update ollama`, then
    # `ixnay reify no-upgrade` when it is safe to restart the daemon.
    ollama = {
      url = "github:pmarreck/ollama/main"; # main, not yolo: this is a FORK of ollama/ollama, whose upstream default is main — and yolo was 13 commits stale, missing the CUDA toolkit pin (edab7d2) that this build requires
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Tailnet-local IMAPS/SMTPS plus the project-aware `post` CLI. Keep this as
    # a portable GitHub input so every NixOS host and CI sees the same source.
    unix-mail-redux = {
      url = "github:pmarreck/unix_mail_redux/yolo";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Independent reminder runtime; retain its validated dependency lock.
    llmsend_reminders.url = "github:pmarreck/llmsend/68c22e73ad5ffec7efa0e23ed4a32bfee84f2a01";

    # Herdr supplies its own tested Nix package for the persistent terminal
    # workspace server and clients. Keep its upstream lock graph intact rather
    # than overriding the Rust/libghostty stack with this host's nixpkgs.
    herdr.url = "github:herdrdev/herdr";

    printable-binary = {
      url = "github:pmarreck/printable_binary/yolo";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Terminal-first diff viewer, pinned to the exact package already proven
    # on Thelio. Retain upstream's Bun/bun2nix dependency graph.
    hunk.url = "github:modem-dev/hunk/0a3cc064931a9d576882baee6daac7cfab3d0bbe";

    # TMOG retired its unversioned Linux download URL at the 1.0 RTM release.
    # Pin the versioned artifact: a mutable version.txt can change independently
    # and break otherwise locked rebuilds. For upgrades, change this URL and
    # tmogVersion together, then run `nix flake update tmog-linux` and the TMOG check.
    tmog-linux = {
      url = "file+https://tmog.org/rtm/downloads/TaskManagerOG-1.1.1-x86_64.AppImage";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, nixpkgs-2605, nixpkgs-2511, nixos-hardware, nixos-wsl, ... }@inputs:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };
      codexApp = pkgs.callPackage ./packages/codex-app.nix { };
      terminalBrowser = pkgs.callPackage ./packages/terminal-browser.nix { };
      tode = pkgs.callPackage ./packages/tode.nix { };
      herdrCore = pkgs.callPackage ./packages/herdr-core.nix { };
      herdrApp = pkgs.callPackage ./packages/herdr-app.nix { };
      # The core reports its version; the app lists its commands without a window.
      herdrCoreSmoke = pkgs.runCommand "herdr-core-smoke-${herdrCore.version}" {
        nativeBuildInputs = [ herdrCore ];
      } ''
        test "$(hc --version)" = "hc ${herdrCore.version}"
        touch "$out"
      '';
      herdrAppSmoke = pkgs.runCommand "herdr-app-smoke-${herdrApp.version}" {
        nativeBuildInputs = [ herdrApp pkgs.jq ];
      } ''
        export HOME="$TMPDIR/home" XDG_CONFIG_HOME="$TMPDIR/home/config"
        mkdir -p "$HOME"
        test "$(herdr-app --version)" = "herdr-app ${herdrApp.version}"
        herdr-app commands | jq -e '[.[].name] | index("space.new") and index("tab.new")' >/dev/null
        touch "$out"
      '';
      herdrPackage = inputs.herdr.packages.${system}.herdr;
      herdrHookRuntime = import ./packages/herdr-hook-runtime.nix {
        inherit pkgs;
        herdrSource = inputs.herdr;
      };
      hunkPackage = inputs.hunk.packages.${system}.default;
      printableBinary = inputs.printable-binary.packages.${system}.printableBinaryZig;
      tmogVersion = "1.1.1";
      tmog = pkgs.callPackage ./packages/tmog.nix {
        src = inputs.tmog-linux;
        version = tmogVersion;
      };
      codexAppSmoke = pkgs.runCommand "codex-app-smoke-${codexApp.version}" {
        nativeBuildInputs = [ codexApp ];
      } ''
        export HOME=/tmp/codex-app-smoke
        export XDG_CONFIG_HOME="$HOME/config"
        export XDG_CACHE_HOME="$HOME/cache"
        mkdir -p "$HOME" "$out"
        cd "$HOME"
        actual="$(chatgpt --version)"
        if [ "$actual" != "${codexApp.version}" ]; then
          printf 'expected Codex app %s, got %s\n' \
            "${codexApp.version}" "$actual" >&2
          exit 1
        fi
        printf '%s\n' "$actual" > "$out/version"
      '';
      todeSmoke = pkgs.runCommand "tode-smoke-${tode.version}" {
        nativeBuildInputs = [ tode ];
      } ''
        export HOME=/tmp/tode-smoke
        export XDG_CONFIG_HOME="$HOME/config"
        export XDG_CACHE_HOME="$HOME/cache"
        export XDG_DATA_HOME="$HOME/data"
        export XDG_STATE_HOME="$HOME/state"
        mkdir -p "$HOME" "$out"
        cd "$HOME"
        actual="$(tode --version)"
        case "$actual" in
          v${tode.version}|${tode.version}) ;;
          *)
            printf 'expected Terminal Code %s, got %s\n' \
              "${tode.version}" "$actual" >&2
            exit 1
            ;;
        esac
        printf '%s\n' "$actual" > "$out/version"
      '';
      terminalBrowserSmoke = pkgs.runCommand "terminal-browser-smoke-${terminalBrowser.version}" {
        nativeBuildInputs = [ terminalBrowser ];
      } ''
        export HOME=/tmp/terminal-browser-smoke
        export XDG_CONFIG_HOME="$HOME/config"
        export XDG_CACHE_HOME="$HOME/cache"
        export XDG_DATA_HOME="$HOME/data"
        export XDG_STATE_HOME="$HOME/state"
        mkdir -p "$HOME" "$out"
        cd "$HOME"
        actual="$(terminal-browser --version)"
        if [ "$actual" != "terminal-browser v${terminalBrowser.version}" ]; then
          printf 'expected Terminal Browser v%s, got %s\n' \
            "${terminalBrowser.version}" "$actual" >&2
          exit 1
        fi
        printf '%s\n' "$actual" > "$out/version"
      '';
      tmogSmoke = pkgs.runCommand "tmog-smoke-${tmog.version}" {
        nativeBuildInputs = [ pkgs.desktop-file-utils ];
      } ''
        desktop_file=${tmog}/share/applications/com.tmog.taskmanager.desktop
        test -x ${tmog}/bin/tmog-task-manager
        test -f "$desktop_file"
        desktop-file-validate "$desktop_file"
        grep -Fqx 'X-AppImage-Version=${tmog.version}' "$desktop_file"
        mkdir -p "$out"
        printf '%s\n' '${tmog.version}' > "$out/version"
      '';
      hunkSmoke = pkgs.runCommand "hunk-smoke-${hunkPackage.version}" {
        nativeBuildInputs = [ hunkPackage ];
      } ''
        actual="$(hunk --version)"
        if [ "$actual" != "${hunkPackage.version}" ]; then
          printf 'expected Hunk %s, got %s\n' \
            '${hunkPackage.version}' "$actual" >&2
          exit 1
        fi
        mkdir -p "$out"
        printf '%s\n' "$actual" > "$out/version"
      '';
      mkHost = pkgsInput: module: pkgsInput.lib.nixosSystem {
        inherit system;

        # `inputs` + `system` reach configuration.nix via specialArgs. Host modules
        # build their own extra nixpkgs scopes from these flake inputs so host-specific
        # nixpkgs config stays in the host module rather than being duplicated here.
        specialArgs = { inherit inputs system codexApp terminalBrowser tmog tode herdrPackage hunkPackage; };

        modules = [ module ];
      };
    in {
      packages.${system} = {
        codex-app = codexApp;
        herdr = herdrPackage;
        llmsend-inbox-remind = inputs.llmsend_reminders.packages.${system}.inboxRemind;
        herdr-hook-runtime = herdrHookRuntime.package;
        build-resources = pkgs.callPackage ./packages/build-resources.nix { };
        terminal-browser = terminalBrowser;
        hunk = hunkPackage;
        inherit tmog tode;
        herdr-core = herdrCore;
        herdr-app = herdrApp;
      };
      checks.${system} = {
        herdr-hook-runtime = herdrHookRuntime.check;
        codex-app = codexAppSmoke;
        terminal-browser = terminalBrowserSmoke;
        hunk = hunkSmoke;
        tmog = tmogSmoke;
        tode = todeSmoke;
        herdr-core = herdrCoreSmoke;
        herdr-app = herdrAppSmoke;
      };

      nixosConfigurations = {
        thelio-nixos = mkHost nixpkgs ./system76_thelio_nixos/configuration.nix;
        # Framework uses the latest released package set for cache hits; the
        # module still receives `inputs.nixpkgs` as its explicit unstable scope.
        framework-nixos = mkHost nixpkgs-2605 ./framework-nixos/configuration.nix;
        tiki-wsl-nixos = nixpkgs-2605.lib.nixosSystem {
          inherit system;
          specialArgs = { inherit inputs system tmog herdrPackage hunkPackage printableBinary; };
          modules = [
            nixos-wsl.nixosModules.default
            ./tiki-wsl-nixos/configuration.nix
          ];
        };
      };
    };
}
