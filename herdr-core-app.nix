{ pkgs, ... }:

# herdr-core (`hc`), which runs terminals and coding agents, and the Herdr desktop app
# that arranges them in spaces. The phone app attaches to the same core over SSH.
let
  herdrCore = pkgs.callPackage ./packages/herdr-core.nix { };
  herdrApp = pkgs.callPackage ./packages/herdr-app.nix { };
in
{
  users.users.pmarreck.packages = [
    herdrCore
    herdrApp
  ];
  # Keep the core and its agents running without a login session.
  users.users.pmarreck.linger = true;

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
