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

## Done (agent session, 2026-12-20)

1. Slack DM round trip works — this session is running over it. Home channel is
   the DM (`slack:D0CUCMDVCC9` in gateway state); `SLACK_HOME_CHANNEL` was not
   needed in .env.
2. Toolset checked. Gmail exposes exactly two tools: `FETCH_EMAILS` and
   `FETCH_MESSAGE_BY_MESSAGE_ID`. No send, reply, forward, draft or label
   tools — the connector is read-only, so "drafts waiting for review" cannot be
   built and SOUL.md no longer promises drafts (see below). Calendar test-called
   on all three calendars: "Jim" (`jimrollenhagen@gmail.com`), "Jim Personal"
   (`primary`), "Family" (`f0m88qotiif1m8gp2cedh3n1hk@group.calendar.google.com`)
   — all return events. Todoist `FIND_TASKS` filter `(today | overdue)` works.
   Two googlecalendar accounts are connected (`googlecalendar_omina-riches`,
   `googlecalendar_pizzle-fulmar`); `primary` resolves to Jim Personal, which
   is the one that matters.
3. Morning brief created — job `8805e65813b6`, `0 4 * * *` in
   America/Detroit, delivers to the Slack DM with `attach_to_session` on so Jim
   can reply to it in thread. Content: the three calendars, Todoist
   today+overdue, last 24h of mail that needs Jim. No drafts section (read-only
   Gmail).
4. Background check created — job `b65c2c5d6406`, `0 7,10,13,16,19 * * *`
   America/Detroit, delivers to the Slack DM. Read-only. Repetition is handled
   by `continuity: true` (each run sees its own previous output) rather than
   `hermes cron notepad`. Replies exactly `[SILENT]` when nothing needs Jim,
   which Hermes turns into no delivery at all.
5. Both jobs fired once on 2026-12-20 for a live check; outputs were delivered
   to the DM.
6. `hermes/SOUL.md` edited: the Gmail rule now says the connector is read-only
   and that reply text goes in the chat for Jim to send, and the background-check
   rule no longer says "draft". Not yet deployed — Jim runs
   `scripts/deploy.sh agent`.

## 2026-12-21: first day of real schedules

- The 04:00 brief ran fine and its output was saved, but delivery failed:
  `GatewayUnavailableError: unsafe_control_permissions (/home/agent/.hermes has
  mode 2770, writable by another user)`. The fix is already in the repo —
  commit `3675321` (private `agent` group) and `fb63eb9` (an assertion so a
  regression fails the deploy, not the 4am cron) — but the running generation
  still shows `Group=users` on `hermes-agent.service`, so those commits are not
  deployed. Jim ran the brief by hand at 06:51 and it delivered.
- Interim: `/home/agent/.hermes` is `700` right now, so deliveries work again.
  That is hand-set and the module chmods the state dir `2770` on every
  activation, so it holds only until the next deploy. Deploying the private
  group is the real fix.
- Email scope, Jim's rule: only the inbox. Mailing lists (openstack-discuss and
  the rest) are filtered out of the inbox themselves, so the query is
  `in:inbox` and nothing else — no `List-Id` or no-reply exclusions, since list
  and automated mail can still carry something he needs. Both job prompts now
  query `in:inbox`.
- The check repeated the "Sloan no school / Milestones closed" item on three
  consecutive runs (10:07, 16:00, 19:00 on the 20th). `continuity` alone was not
  enough. The prompt now states a hard no-repeat rule and says to answer
  `[SILENT]` when everything found has already been reported; the 07:00 run on
  the 21st was correctly silent.

## 2026-12-23: home channel is now repo config

- Earlier note said the DM home channel came from gateway state and
  `SLACK_HOME_CHANNEL` was not needed. That was wrong for the long run: `/sethome`
  persists into `HERMES_HOME/config.yaml`, and the module overwrites that file
  from `hermes/config.yaml` on every activation — so every deploy dropped the
  home channel and the gateway asked for one again.
- Fixed in `hermes/config.yaml`: `platforms.slack.home_channel` =
  `{platform: slack, chat_id: D0CUCMDVCC9, name: "klaus DM"}` with
  `platforms.slack.enabled: true`. Verified with the real loader
  (`load_gateway_config`): slack enabled, home resolves to the DM. `deliver:
  slack` jobs and gateway notices now have a home channel that survives
  deploys. Do not run `/sethome` instead — it writes to the same file the module
  owns.
- Note the `platforms:` block is otherwise entirely commented out in that file;
  this is the only live addition.

## Open questions

- The assistant's name. The Slack app is installed as **@klaus** — if that is
  the name, say so and it goes into SOUL.md in the same deploy.
- Gmail drafts: impossible with the current connector. Options are (a) accept
  read-only and have reply text pasted in chat, or (b) set up the
  `google-workspace` skill's own OAuth client for drafts only. Nothing changed.
- Check interval: is every 3h, 07:00–19:00, right?
- Tailscale on every host (Jim wants the whole lab on the tailnet). This is a
  separate plan: add `services.tailscale` to the shared guest module and hyper,
  and decide on auth keys (the secret stays out of the repo) and ACLs. Then
  `tailscale serve --bg 9120` on agent gives the Webapp a private HTTPS URL,
  which Hermes Mobile (iOS) needs, along with Nous Portal OAuth. Not started.
  Until then, use the Slack iOS app.
