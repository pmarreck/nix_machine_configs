{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  makeWrapper,
  copyDesktopItems,
  makeDesktopItem,
  libxkbcommon,
  libxcb,
  libX11,
  libXcursor,
  libXi,
  libXrandr,
  vulkan-loader,
  wayland,
  libGL,
  fontconfig,
  freetype,
}:

# The Herdr desktop app: a window onto herdr-core's spaces, tabs and agents.
# Upstream ships a prebuilt binary for conventional Linux systems; patch its
# linked libraries and give it the ones it opens at run time (Vulkan, Wayland,
# X11). Usage telemetry is on by default upstream, so the wrapper turns it off.
# Its self-update downloads cannot replace a store path, so Nix stays in charge.
let
  runtimeLibs = [
    vulkan-loader
    wayland
    libxkbcommon
    libxcb
    libX11
    libXcursor
    libXi
    libXrandr
    libGL
    fontconfig
    freetype
  ];
in
stdenv.mkDerivation (finalAttrs: {
  pname = "herdr-app";
  version = "0.1.18";

  src = fetchurl {
    url = "https://releases.herdr.dev/app/${finalAttrs.version}/herdr-app-linux-x86_64.tar.gz";
    hash = "sha256-ihHt153UCzSfcobPUZELYuIRNtr48DAFqf0sTcWDD4M=";
  };

  nativeBuildInputs = [
    autoPatchelfHook
    makeWrapper
    copyDesktopItems
  ];
  buildInputs = [
    stdenv.cc.cc.lib
    libxcb
    libxkbcommon
  ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 herdr-app "$out/libexec/herdr-app/herdr-app"
    install -Dm644 herdr-app.svg "$out/share/icons/hicolor/scalable/apps/herdr-app.svg"
    install -Dm644 LICENSE "$out/share/licenses/herdr-app/LICENSE"
    makeWrapper "$out/libexec/herdr-app/herdr-app" "$out/bin/herdr-app" \
      --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs} \
      --set HERDR_TELEMETRY 0 \
      --set DO_NOT_TRACK 1
    runHook postInstall
  '';

  desktopItems = [
    (makeDesktopItem {
      name = "herdr-app";
      desktopName = "Herdr";
      comment = "Terminals and coding agents";
      exec = "herdr-app";
      icon = "herdr-app";
      categories = [ "Development" "TerminalEmulator" ];
      startupWMClass = "herdr-app";
    })
  ];

  meta = {
    description = "Desktop app for herdr-core terminals and coding agents";
    homepage = "https://herdr.dev/";
    license = lib.licenses.asl20;
    platforms = [ "x86_64-linux" ];
    mainProgram = "herdr-app";
  };
})
