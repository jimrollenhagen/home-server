# hyper — the NixOS host. Everything below is the whole hypervisor.
{ lib, pkgs, net, ... }:
{
  imports = [
    ../../modules/constants.nix
    ../../modules/keys.nix
    ../../modules/agent-access.nix
    ../../modules/herdr.nix
    # The hypervisor reports its own host metrics and journal to the
    # observability guest — same module every guest imports.
    ../../modules/otel-agent.nix
    ./disko.nix
  ];

  networking.hostName = "hyper";
  networking.domain = net.host.domain;   # hyper.mgmt.rollenhagen.me
  # ZFS requires a stable 8-hex-digit host id. Any random value works; do not
  # reuse it on a second machine.
  networking.hostId = "3f2a9c14";

  time.timeZone = "UTC";

  boot.loader.systemd-boot.enable = true;
  # If the firmware refuses to write EFI variables ("cannot create EFI variable"
  # during install), set this to false and add
  #   boot.loader.efi.efiSysMountPoint = "/boot";
  #   boot.loader.grub.efiInstallAsRemovable = ... (or use systemd-boot with
  #   the removable path). Check `efibootmgr` output first.
  boot.loader.efi.canTouchEfiVariables = true;

  # SATA + USB in the initrd. Compare against the hardware-configuration.nix that
  # `nixos-generate-config` produces on the real box and keep anything it adds.
  boot.initrd.availableKernelModules = [
    "ahci"
    "nvme"
    "sd_mod"
    "sr_mod"
    "usbhid"
    "xhci_pci"
  ];

  hardware.cpu.intel.updateMicrocode = true;

  # Root is ext4; ZFS is here only for the array. `ark` is imported in stage 2,
  # so a broken ZFS module build can no longer stop the host from booting.
  boot.supportedFilesystems = [ "zfs" ];
  boot.zfs.extraPools = [ "ark" ];
  # Inert without a ZFS root, but it is the documented value from 26.11 on and
  # silences the nixpkgs warning.
  boot.zfs.forceImportRoot = false;
  # Kernel: left at the nixpkgs default. `latestCompatibleLinuxPackages` is
  # deprecated and now just resolves to the default kernel. If a ZFS/kernel
  # mismatch ever shows up, pin explicitly:
  #   boot.kernelPackages = pkgs.linuxPackages_6_12;

  # ---------------------------------------------------------------------------
  # Network: one 802.1Q sub-interface per VLAN, one bridge per VLAN on top.
  # The scripted backend is used deliberately: networking.vlans / .bridges /
  # .interfaces all behave predictably there, and this host has static config.
  # ---------------------------------------------------------------------------
  networking = {
    useDHCP = false;
    useNetworkd = false;

    vlans = {
      vlan10 = { id = 10; interface = net.iface; };
      vlan20 = { id = 20; interface = net.iface; };
      vlan30 = { id = 30; interface = net.iface; };
      vlan40 = { id = 40; interface = net.iface; };
      vlan50 = { id = 50; interface = net.iface; };
    };

    # Host management address lives on the VLAN, not on a bridge.
    interfaces.vlan10.ipv4.addresses = [
      { inherit (net.host) address; prefixLength = net.host.prefix; }
    ];

    defaultGateway = net.gateway;
    nameservers = net.dns;

    # Bridges carry guest traffic only — no host address on these.
    bridges = {
      br20.interfaces = [ "vlan20" ];
      br30.interfaces = [ "vlan30" ];
      br40.interfaces = [ "vlan40" ];
      br50.interfaces = [ "vlan50" ];
    };

    firewall = {
      enable = true;
      allowedTCPPorts = [ 22 ];
    };
  };

  # ---------------------------------------------------------------------------
  # Virtualization
  # ---------------------------------------------------------------------------
  virtualisation.libvirtd = {
    enable = true;
    qemu = {
      runAsRoot = false;
      # virtiofsd is out-of-tree and lives in its own package; without this,
      # `virsh start` fails with "Unable to find a satisfying virtiofsd".
      # nixpkgs links these into /var/lib/qemu/vhost-user, which libvirt scans.
      vhostUserPackages = [ pkgs.virtiofsd ];
    };
    allowedBridges = [ "br20" "br30" "br40" "br50" ];
  };

  # Defines the guest domains from the XML checked into hosts/*/domain.xml.
  # `virsh define` is idempotent; the XML paths are flake paths, so Nix copies
  # them into the store and they cannot drift from git.
  systemd.services.libvirt-domains = {
    description = "Define libvirt domains from the flake";
    wantedBy = [ "multi-user.target" ];
    after = [ "libvirtd.service" ];
    requires = [ "libvirtd.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.libvirt}/bin/virsh define ${./../plex/domain.xml}
      ${pkgs.libvirt}/bin/virsh autostart plex
      ${pkgs.libvirt}/bin/virsh define ${./../edge/domain.xml}
      ${pkgs.libvirt}/bin/virsh autostart edge
      ${pkgs.libvirt}/bin/virsh define ${./../agent/domain.xml}
      ${pkgs.libvirt}/bin/virsh autostart agent
      ${pkgs.libvirt}/bin/virsh define ${./../arr/domain.xml}
      ${pkgs.libvirt}/bin/virsh autostart arr
      ${pkgs.libvirt}/bin/virsh define ${./../observability/domain.xml}
      ${pkgs.libvirt}/bin/virsh autostart observability
    '';
  };

  # ---------------------------------------------------------------------------
  # Users / access
  # ---------------------------------------------------------------------------
  users.users.jim = {
    isNormalUser = true;
    # Pinned: uid 1000 owns the media and config on `ark`, and every guest
    # that mounts it must agree. See modules/guest.nix.
    uid = 1000;
    extraGroups = [ "wheel" "libvirtd" ];
    initialPassword = "changeme"; # change with `passwd` on first login
  };

  # Without this, a bare `virsh` as a normal user talks to qemu:///session, which
  # is an empty libvirt instance — the domains live in qemu:///system.
  environment.variables.LIBVIRT_DEFAULT_URI = "qemu:///system";
  security.sudo.wheelNeedsPassword = false;

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  # ---------------------------------------------------------------------------
  # Housekeeping
  # ---------------------------------------------------------------------------
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  # Same as the guests: a closure pushed over ssh is refused unless the receiving
  # user is trusted. jim already has passwordless root here, so this adds nothing
  # to what he can do — it only lets `nixos-rebuild --target-host jim@hyper` copy.
  nix.settings.trusted-users = [ "jim" ];
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  nix.optimise.automatic = true;
  system.autoUpgrade.enable = false; # you pick the moment

  # Cap the ARC. Uncapped, ZFS on Linux defaults to half of RAM (~16 GiB here)
  # and sat at ~12 GiB while the guests were given 22 GiB of a 31 GiB box —
  # the host ran with zram swap full and a load average near 20. Budget:
  # guests 14 GiB (plex 6, arr 2, agent 4, edge 2) + 3 GiB reserved for the
  # observability guest + ARC 8 GiB + ~5 GiB for the host, qemu/virtiofsd
  # overhead and zram = 30 of 32, leaving 2 GiB slack. Resize this whenever a
  # guest's <memory> changes. The ARC shrinks under pressure, but not fast
  # enough to stop the kernel swapping guest memory out first.
  boot.extraModprobeConfig = ''
    options zfs zfs_arc_max=${toString (8 * 1024 * 1024 * 1024)}
  '';

  services.zfs.autoScrub.enable = true;
  services.zfs.trim.enable = false;
  zramSwap.enable = true;

  environment.systemPackages = with pkgs; [
    git
    htop
    libvirt
    qemu_kvm
    tmux
    tree
    virt-manager
    vim
  ];

  system.stateVersion = "26.05";
}
