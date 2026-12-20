{
  lib,
  stdenvNoCC,
  fetchurl,
  dpkg,
}:

stdenvNoCC.mkDerivation rec {
  pname = "ampinstmgr";
  version = "2.8.0.12";

  src = fetchurl {
    url = "https://cdn-repo.c7rs.com/ampinstmgr-${version}.x86_64.deb";
    hash = "sha256-OPTOYRJtY+9uekmdCFqZoCoUSq4smqjv9buV/Z+KZPc=";
  };

  nativeBuildInputs = [ dpkg ];

  # ampinstmgr is a self-contained .NET single-file ELF with an appended
  # application bundle. Stripping or patchelf corrupts the bundle; runtime
  # dynamic linking is handled by programs.nix-ld instead.
  dontStrip = true;
  dontPatchELF = true;
  dontConfigure = true;
  dontBuild = true;

  unpackPhase = ''
    runHook preUnpack
    dpkg-deb -x "$src" .
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/opt/cubecoders/amp" "$out/bin"
    cp -a opt/cubecoders/amp/. "$out/opt/cubecoders/amp/"
    chmod +x "$out/opt/cubecoders/amp/ampinstmgr"
    ln -s "$out/opt/cubecoders/amp/ampinstmgr" "$out/bin/ampinstmgr"
    runHook postInstall
  '';

  meta = {
    description = "CubeCoders AMP Instance Manager";
    homepage = "https://cubecoders.com/AMP";
    license = lib.licenses.unfree;
    platforms = [ "x86_64-linux" ];
    mainProgram = "ampinstmgr";
  };
}
