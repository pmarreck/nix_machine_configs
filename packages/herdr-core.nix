{
  lib,
  stdenvNoCC,
  fetchurl,
}:

# herdr-core (`hc`): the terminal runtime the Herdr desktop and phone apps
# attach to. Upstream ships a static binary; pin the release here instead of
# the curl installer so every host runs the same core and `hc update` cannot
# replace it behind Nix's back.
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "herdr-core";
  version = "0.1.22";

  src = fetchurl {
    url = "https://releases.herdr.dev/core/${finalAttrs.version}/herdr-core-linux-x86_64.tar.gz";
    hash = "sha256-MFTsOZLOgMVxXXIcqp3O+mBWch0V3BE/R1CvznY7pd8=";
  };

  sourceRoot = ".";
  dontBuild = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 herdr-core "$out/bin/herdr-core"
    ln -s herdr-core "$out/bin/hc"
    install -Dm644 LICENSE "$out/share/licenses/herdr-core/LICENSE"
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    test "$("$out/bin/hc" --version)" = "hc ${finalAttrs.version}"
  '';

  meta = {
    description = "Herdr's terminal runtime for programs and coding agents";
    homepage = "https://herdr.dev/core/";
    license = lib.licenses.asl20;
    platforms = [ "x86_64-linux" ];
    mainProgram = "hc";
  };
})
