# Turns the pikiosk system into a flashable SD image. Only the image build uses
# this; see `pikiosk-image` in flake.nix and docs/runbooks/pikiosk-nixos.md.
#
# The image holds no secrets. The SSH host key and saved state are added to the
# card after flashing.
{
  config,
  lib,
  modulesPath,
  ...
}:
let
  loader = config.boot.loader.raspberry-pi;
  inherit (config.system.build) toplevel;
in
{
  imports = [ (modulesPath + "/installer/sd-card/sd-image.nix") ];
  disabledModules = [ (modulesPath + "/profiles/all-hardware.nix") ];
  hardware.enableAllHardware = lib.mkForce false;

  image.baseName = "pikiosk";
  sdImage = {
    compressImage = false;
    # Room for the default system plus two older ones, about 60 MB each.
    firmwareSize = 512;
    populateFirmwareCommands = "${loader.firmwarePopulateCmd} -c ${toplevel} -f ./firmware";
    populateRootCommands = "mkdir -p ./files/boot/firmware";
  };
}
