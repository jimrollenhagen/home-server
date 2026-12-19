# Personal assistant ("dot") on the agent VM

A ChatGPT-dots-style always-on assistant built from Hermes on `agent`
(10.20.0.30): reachable in a Slack DM and the Hermes Webapp, connected to
Gmail, Google Calendar and Todoist, running a 4am brief and quiet background
checks. This file is the hand-off: what is done, what Jim does next, what the
agent does after that, and the open questions. A fresh Hermes session can pick
up from here.

## What a dot is, and the Hermes equivalent

OpenAI's dots (DevDay, 2026-09-29; openai.com/index/introducing-dots,
learn.chatgpt.com/docs/dots): an always-on agent with its own computer, one
memory across ChatGPT/Slack/voice, notes on your preferences, wakes itself to
follow up, read-only "proactive research" when idle, custom allow/approve/block
rules, Activity view, pause.

| dot feature | Hermes piece |
|---|---|
| always on | `hermes-agent.service` (NixOS module, modules/hermes-agent.nix) |
| reach it anywhere | Slack gateway (Socket Mode) + Webapp; iOS later via Hermes Mobile |
| memory | Hermes memory, skills, session search |
| wakes itself | cron: one-off follow-ups it schedules itself |
| proactive research | a read-only cron sweep every few hours |
| apps | hosted connectors: gmail, googlecalendar, todoist_mcp |
| rules | hermes/SOUL.md, plus Gmail send tools switched off at the connector |
| activity / pause | Webapp job history; `hermes pause` / `hermes resume` |

Gaps, accepted: no separate auto-review layer (rules beyond the disabled tools
are instructions in SOUL.md), no Activity dashboard, no phone calls.

## Decisions

- Runs on `agent`, as the existing gateway. No separate profile.
- Slack (personal workspace) is the main channel; Webapp for the browser;
  iOS later.
- Gmail: read freely, drafts only, never send (enforced by disabling the send
  tools). Calendar: read freely, ask before create/move/delete/RSVP. Todoist:
  add/complete/reschedule freely, ask before deleting.
- Time zone America/Detroit. Morning brief at 04:00. Quiet hours 21:00–04:00.
- Scheduled jobs use the default model (DeepSeek Flash) to keep cost down.

## Done (commit 2414570)

- `hermes/config.yaml`: `timezone: "America/Detroit"`; `webapp.enabled: true`
  on 127.0.0.1:9120.
- `hermes/SOUL.md`: persona plus the assistant rules above, installed by
  `hermesHomeFiles."SOUL.md"` in modules/hermes-agent.nix.
- Agent toplevel builds.
- Connectors connected (account-level, not in this repo): Gmail
  (jim@jimrollenhagen.com), Google Calendar, Todoist. Gmail and Todoist
  answered real calls. Calendar has not been test-called yet.
- Slack app manifest written to `/home/agent/.hermes/slack-manifest.json`
  (regenerate with `hermes slack manifest --agent-view --write`).

## Jim: next steps

1. Deploy, on hyper:

       git pull && scripts/deploy.sh agent

   This restarts the gateway, which may end the session that wrote this file.

2. Create the Slack app:
   - api.slack.com/apps → Create New App → From an app manifest → personal
     workspace → paste `/home/agent/.hermes/slack-manifest.json`.
   - Settings → Socket Mode → on → app-level token with `connections:write`
     (`xapp-…`).
   - Install App → Install to Workspace → copy the bot token (`xoxb-…`).
   - Your Slack profile → ⋮ → Copy member ID (`U…`).

3. Add the secrets to `/home/agent/.hermes/.env` by hand (not in this repo,
   not in chat):

       SLACK_BOT_TOKEN=xoxb-...
       SLACK_APP_TOKEN=xapp-...
       SLACK_ALLOWED_USERS=U...

   Then on agent: `sudo systemctl restart hermes-agent`.

4. Open the Webapp and switch off Gmail sending:

       ssh -L 9120:127.0.0.1:9120 agent@agent.apps.rollenhagen.me
       hermes webapp --no-open     # on agent; open the one-use link it prints

   Capabilities → Connectors → Gmail: switch off send, reply and forward.
   Keep the draft tools on. This setting is a Nous Portal account policy, not
   repo state. Note which tools you switched off.

5. DM the bot in Slack, then start a Hermes session and say "continue
   PLAN-assistant.md".

## Agent: after Slack works

1. Check the Slack DM round trip. Set the DM as the Slack home channel
   (`SLACK_HOME_CHANNEL` in .env, or `/sethome` in the DM).
2. Check that the Gmail send tools Jim disabled are gone from the toolset.
   Test-call Google Calendar (list today's events).
3. Create the morning brief:
   - schedule `0 4 * * *` (agent time zone), deliver to Slack home
   - content: today's calendar; Todoist items due today or overdue; email
     from the last 24h that needs Jim (replies owed, deadlines, anything from
     a person rather than a list); drafts waiting for review. Short; skip
     empty sections.
4. Create the background check:
   - schedule every 3h from 07:00 to 19:00 Eastern; deliver to Slack home
   - read-only: notice, draft, report. Message only when something is
     time-sensitive or needs a decision; otherwise deliver nothing. Track what
     has already been flagged in the job's notepad (`hermes cron notepad`) so
     it does not repeat itself.
5. Run each job once (`hermes cron run <id>`) and show Jim the output.
6. Add the assistant's name to hermes/SOUL.md once Jim picks one; commit;
   Jim deploys.

## Open questions

- The assistant's name.
- Check interval: is every 3h, 07:00–19:00, right?
- Tailscale on every host (Jim wants the whole lab on the tailnet). This is a
  separate plan: add `services.tailscale` to the shared guest module and hyper,
  and decide on auth keys (the secret stays out of the repo) and ACLs. Then
  `tailscale serve --bg 9120` on agent gives the Webapp a private HTTPS URL,
  which Hermes Mobile (iOS) needs, along with Nous Portal OAuth. Not started.
  Until then, use the Slack iOS app.
