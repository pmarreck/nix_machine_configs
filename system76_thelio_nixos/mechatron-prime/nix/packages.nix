{ pkgs, llmsendWriteNote ? null }:
let
  resourcePmu = pkgs.stdenv.mkDerivation {
    pname = "mechatron-prime-resource-pmu";
    version = "1";
    src = ../scripts/resource_pmu.c;
    dontUnpack = true;
    strictDeps = true;
    buildPhase = ''
      runHook preBuild
      "$CC" -std=c11 -Wall -Wextra -Werror -O2 "$src" -o mechatron-prime-resource-pmu
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 mechatron-prime-resource-pmu "$out/bin/mechatron-prime-resource-pmu"
      runHook postInstall
    '';
  };
  provisionBroker = import ./provision-package.nix { inherit pkgs; };
  notificationSource = pkgs.runCommand "mechatron-notification-source" {} ''
    mkdir -p "$out/notifications"
    cp ${../notifications}/*.lua "$out/notifications/"
  '';
  notifications = pkgs.writeShellApplication {
    name = "mechatron-prime-notifications";
    runtimeInputs = [
      pkgs.coreutils pkgs.git pkgs.sqlite
      (pkgs.luajit.withPackages (ps: [ ps.cjson ]))
      (if llmsendWriteNote == null then
        throw "Notification packaging requires the pinned LLMsend writeNote package"
      else llmsendWriteNote)
    ];
    text = ''exec luajit ${notificationSource}/notifications/main.lua "$@"'';
  };
  mechatronProvision = pkgs.writeShellApplication {
    name = "provision-mechatron-webhooks";
    # policy.bash is concatenated whole. Provision calls the retry helpers.
    # The badge and queue helpers in that file are for the worker, and
    # ShellCheck cannot see that split from this composed script.
    excludeShellChecks = [ "SC2329" ];
    runtimeInputs = [ pkgs.coreutils pkgs.gh pkgs.jq ];
    text = builtins.readFile ../scripts/policy.bash
      + "\n"
      + builtins.readFile ../scripts/provision-mechatron-webhooks;
  };
  mechatronCi = pkgs.writeShellApplication {
    name = "mechatron-ci";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.git pkgs.jq mechatronProvision ];
    text = builtins.readFile ../scripts/mechatron-ci;
  };
  mechatronControl = pkgs.writeShellApplication {
    name = "mechatron-prime-control";
    excludeShellChecks = [ "SC2329" ];
    runtimeInputs = [ pkgs.coreutils pkgs.jq pkgs.sqlite pkgs.systemd pkgs.util-linux ];
    text = builtins.readFile ../scripts/policy.bash
      + "\n"
      + builtins.readFile ../scripts/status_store.bash
      + "\n"
      + builtins.readFile ../scripts/admission_drain.bash
      + "\n"
      + builtins.readFile ../scripts/control_lib.bash
      + "\n"
      + builtins.readFile ../scripts/mechatron-prime-control;
  };
  mechatronRuntime = pkgs.writeShellApplication {
    name = "mechatron-runtime";
    inheritPath = false;
    runtimeInputs = [ pkgs.coreutils pkgs.diffutils pkgs.jq pkgs.util-linux ];
    text = builtins.readFile ../scripts/runtime_approvals_edit.bash
      + "\n"
      + builtins.readFile ../scripts/mechatron-runtime.bash;
  };
  worker = pkgs.writeShellApplication {
    name = "mechatron-prime-worker";
    # Signal traps dispatch these helpers by name, which ShellCheck cannot
    # recognize as direct invocations in the composed package script.
    excludeShellChecks = [ "SC2329" ];
    runtimeInputs = [
      pkgs.attic-client
      pkgs.bash
      pkgs.coreutils
      pkgs.diffutils
      pkgs.findutils
      pkgs.git
      pkgs.gnugrep
      pkgs.gnutar
      pkgs.jq
      pkgs.nix
      pkgs.sqlite
      pkgs.util-linux
    ];
    text = builtins.readFile ../scripts/policy.bash
      + "\n"
      + builtins.readFile ../scripts/status_store.bash
      + "\n"
      + builtins.readFile ../scripts/admission_drain.bash
      + "\n"
      + builtins.readFile ../scripts/control_lib.bash
      + "\n"
      + builtins.readFile ../scripts/runtime_budget.bash
      + "\n"
      + builtins.readFile ../scripts/admission_priority.bash
      + "\n"
      + builtins.readFile ../scripts/queue_claim.bash
      + "\n"
      + builtins.readFile ../scripts/cache_policy.bash
      + "\n"
      + builtins.readFile ../scripts/resource_accounting.bash
      + "\n"
      + builtins.readFile ../scripts/target_batch.bash
      + "\n"
      + ''export MECHATRON_PROVENANCE_PREPARE=${../scripts/provenance_prepare.bash}
          export MECHATRON_PROVENANCE_COLLECTOR=${../scripts/provenance.bash}
          export MECHATRON_PMU_HELPER=${resourcePmu}/bin/mechatron-prime-resource-pmu
        ''
      + "\n"
      + builtins.readFile ../scripts/worker.bash;
  };
in
{
  inherit mechatronCi mechatronControl mechatronRuntime worker notifications provisionBroker;
}
