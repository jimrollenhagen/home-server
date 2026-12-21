# Hermes runs as the `agent` systemd service on the agent VM, from the upstream
# NixOS module rather than the curl installer: no venv drift, a hardened unit,
# restart on boot, and config that comes from this repo.
#
# Imported by hosts/agent only. Everything else in the lab has no business
# running an agent.
{ inputs, config, ... }:
let
  svc = config.services.hermes-agent;
in
{
  imports = [ inputs.hermes-agent.nixosModules.default ];

  services.hermes-agent = {
    enable = true;

    # The account already exists (modules/agent-access.nix) and holds the key to
    # the rest of the lab, so the service runs as it instead of a second
    # `hermes` user that would own nothing.
    user = "agent";
    # The agent's own group (modules/agent-access.nix), not `users`. The module
    # makes the state dir 2770 setgid, and Hermes refuses a group-writable home
    # when the group is shared — so a shared group here means a gateway that
    # comes up but answers no CLI, and cron jobs that fail with
    # unsafe_control_permissions after every deploy.
    group = "agent";
    createUser = false;

    # The module sets HOME to stateDir for the service, not to the user's passwd
    # home. Pointing it at the agent's home is what lets ssh and git see
    # /home/agent/.ssh and the checkout; HERMES_HOME becomes
    # /home/agent/.hermes, the same layout the standard installer produced.
    stateDir = "/home/agent";

    # config.yaml is versioned here and copied to HERMES_HOME on every
    # activation. Consequence: `hermes config set` is refused (the module writes
    # a `.managed` marker), so a setting change is an edit here plus
    # `scripts/deploy.sh agent`. Secrets are NOT in this file.
    configFile = ../hermes/config.yaml;

    # The persona and the personal-assistant rules (what it may do alone in
    # Gmail, Calendar and Todoist, and what needs Jim). Versioned here for the
    # same reason as config.yaml; edit, commit, deploy.
    hermesHomeFiles."SOUL.md" = ../hermes/SOUL.md;

    # Puts the CLI on PATH and exports HERMES_HOME system-wide, so an
    # interactive `hermes` shares state with the gateway instead of making a
    # second ~/.hermes.
    addToSystemPackages = true;
  };

  # Cron jobs run in `systemd-run --user` scopes, which need a user manager for
  # the service uid. The module only enables lingering when it creates the user.
  users.users.agent.linger = true;

  # The private-group rule above is a runtime invariant, not a preference: the
  # module chmods the state dir 2770 setgid on every activation, and Hermes only
  # tolerates group-write when the group is the owner's own private group. Put
  # `users` back by mistake and the deploy succeeds while every cron run fails at
  # 4am with unsafe_control_permissions — so fail the deploy instead of the cron.
  assertions = [{
    assertion = svc.group == svc.user;
    message = ''
      services.hermes-agent.group must equal services.hermes-agent.user (a
      private, same-named group). With a shared group such as `users`, Hermes
      refuses its own state dir as unsafe_control_permissions and every cron
      job fails. See modules/agent-access.nix.
    '';
  }];
}
