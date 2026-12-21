# The automation account, on the host and in every guest.
#
# It has exactly the privileges listed in `agentSudo` below, and nothing else.
# Every entry generates both a script at a fixed path and the sudoers line that
# allows it, from one source — sudoers is never edited by hand and there is no
# NOPASSWD: ALL.
#
# The list is deliberately trivial today. Deploying Nix from the agent is a
# later, separately reviewed change (PLAN-agent.md §8); adding an entry here is
# the only way to widen the grant, and it is a root grant.
{ lib, pkgs, net, ... }:
let
  agentSudo = [
    {
      name = "echo";
      script = ''exec ${pkgs.coreutils}/bin/echo "$@"'';
    }
  ];

  installScripts =
    # /usr/local does not exist on NixOS — activation creates /usr/bin for
    # /usr/bin/env and nothing else — so make the directory before installing
    # into it. `install -d` creates parents, like mkdir -p.
    ''
      install -d -m 0755 /usr/local/sbin
    ''
    + lib.concatMapStrings (c: ''
      install -m 0755 ${pkgs.writeShellScript "agent-${c.name}" c.script} \
        /usr/local/sbin/agent-${c.name}
    '') agentSudo;
in
{
  imports = [ ./constants.nix ];

  # The agent gets a private group, not the shared `users` group.
  #
  # Hermes' CLI refuses to use a gateway whose control socket sits in a home
  # that another user can write to, and it counts group-write as another user
  # unless the group is the owner's own private one. The gateway's NixOS module
  # chmods the state dir 2770 on every activation, so the mode is not ours to
  # lower — the group has to be private instead. Left on `users` (every human
  # in the lab), the gateway starts fine at boot but every cron run fails with
  # `unsafe_control_permissions`, and the hand-fix is reverted by the next
  # deploy.
  #
  # Membership is part of "private": do not add jim (or anything else) to this
  # group to share files — gr_mem must stay empty or the same check fires again,
  # and modules/hermes-agent.nix asserts that the service runs as agent:agent.
  users.groups.agent = {
    # Same number as the user, the usual private-group convention.
    gid = 1001;
  };

  users.users.agent = {
    isNormalUser = true;
    # Pinned next to jim = 1000 (modules/guest.nix, hosts/hyper).
    uid = 1001;
    group = "agent";
    description = "automation";
    # The robot's own key (nothing, until it is generated on the agent VM) plus
    # the human keys, so a broken ssh-agent on the VM is not a lockout.
    openssh.authorizedKeys.keys = net.agentKeys ++ net.adminKeys;
  };

  # Real files at a fixed path. sudo resolves symlinks before matching, so a
  # rule pointing at /run/current-system/sw/bin would never fire.
  system.activationScripts.agent-sudo = installScripts;

  security.sudo.extraRules = [{
    users = [ "agent" ];
    commands = map (c: {
      command = "/usr/local/sbin/agent-${c.name}";
      options = [ "NOPASSWD" ];
    }) agentSudo;
  }];
}
