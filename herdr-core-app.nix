{ pkgs, ... }:

# herdr-core (`hc`), which runs terminals and coding agents, and the Herdr desktop app
# that arranges them in spaces. The phone app attaches to the same core over SSH.
let
  herdrCore = pkgs.callPackage ./packages/herdr-core.nix { };
  herdrApp = pkgs.callPackage ./packages/herdr-app.nix { };
  # herdr-core's own settings, read for each delivery. A live test (2026-11-28) showed
  # `hc send` pastes onto a person's unsent draft once draft_wait runs out, so: no notes
  # of its own (nothing here uses them), and a long hold for everything else.
  herdrCoreConfig = pkgs.writeText "herdr-core-config.toml" ''
    # Managed by nix_machine_configs (herdr-core-app.nix).
    # No notes to parent agents and no <hc> tags around sent text.
    notes = false
    # Seconds a person's unfinished draft holds sends after their last key (default 60).
    draft_wait = 600
  '';
in
{
  users.users.pmarreck.packages = [
    herdrCore
    herdrApp
  ];
  # Keep the core and its agents running without a login session.
  users.users.pmarreck.linger = true;
  systemd.user.tmpfiles.users.pmarreck.rules = [
    "L+ %h/.config/herdr-core/config.toml - - - - ${herdrCoreConfig}"
  ];

  # herdr-core starts every program with its own server's environment, not the
  # requesting shell's, so the server must start from a login shell: agents then get
  # the same PATH (including the rm-safe shim and project tools) and settings as in an
  # interactive terminal. `hc server start` does nothing while a server runs and
  # otherwise starts one as herdr-core's own transient unit, whose programs survive
  # server restarts; this unit only makes sure a server runs after boot.
  systemd.user.services.herdr-core = {
    description = "Start herdr-core with the login environment";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = "pmarreck";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.bashInteractive}/bin/bash -lc 'exec ${herdrCore}/bin/hc server start'";
    };
  };
}
