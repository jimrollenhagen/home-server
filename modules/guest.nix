# Shared config for every guest. Host-specific bits live in hosts/<name>/.
{ config, lib, pkgs, modulesPath, net, ... }:
{
  imports = [
    ./constants.nix
    ./keys.nix
    ./agent-access.nix
    ./herdr.nix
    # Host metrics + journald, shipped to the observability VM. Same module on
    # the host (hosts/hyper/default.nix imports it directly).
    ./otel-agent.nix

    # virtio_blk/virtio_pci/virtiofs/9p in the initrd. Without this the guest
    # kernel cannot see /dev/vda, so the root device never appears and boot drops
    # to emergency mode with "Timed out waiting for /dev/disk/by-label/nixos".
    # nixpkgs' disk-image module does not pull this in on its own.
    "${modulesPath}/profiles/qemu-guest.nix"
  ];

  # Guests boot BIOS/GRUB, which matches the domain XML (no UEFI firmware).
  #
  # nixpkgs' disk-image module (used by system.build.images.qemu) sets these
  # too; keeping identical values here means one config both builds the image
  # and serves as the runtime config for `nixos-rebuild --target-host`.
  boot.loader.grub.enable = true;

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
    autoResize = true;
  };

  # Expand the root partition to fill the zvol on first boot.
  boot.growPartition = true;

  # Serial console, so `virsh console <name>` works from the host.
  boot.kernelParams = [ "console=ttyS0,115200n8" ];
  systemd.services."serial-getty@ttyS0".enable = true;

  services.qemuGuest.enable = true;

  users.users.jim = {
    isNormalUser = true;
    # Pinned, with `agent` pinned to 1001 in modules/agent-access.nix. Left to
    # allocation, the uid depends on which account is created first, and on
    # arr and agent `agent` got 1000 — so the files on `ark` owned by 1000
    # (jim on hyper) showed up as agent's in the guest. NixOS will NOT renumber
    # an existing user ("warning: not applying UID change"); a guest built
    # before this needs the manual swap in README.md.
    uid = 1000;
    extraGroups = [ "wheel" ];
    initialPassword = "changeme";
  };
  security.sudo.wheelNeedsPassword = false;

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  # eth0 instead of enp1s0/ens3 — the guests address their NIC by name in
  # hosts/*/default.nix, and virtio NIC names are not worth predicting.
  networking.usePredictableInterfaceNames = false;
  networking.useDHCP = false;
  networking.nameservers = net.dns;
  networking.firewall.enable = true;
  networking.firewall.allowedTCPPorts = [ 22 ];

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  # root SSH is disabled above, so deployments run as jim. Pushing a closure over
  # SSH needs the receiving user to be trusted, or nix-copy-closure is refused.
  nix.settings.trusted-users = [ "jim" ];
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  nix.optimise.automatic = true;
  system.autoUpgrade.enable = false;

  time.timeZone = "UTC";

  environment.systemPackages = with pkgs; [ curl htop vim ];

  system.stateVersion = "26.05";
}
