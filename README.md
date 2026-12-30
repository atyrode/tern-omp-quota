# OMP Quota for Tern

A status bar widget for people who use several Anthropic, OpenAI and Google
accounts through [OMP](https://github.com/can1357/oh-my-pi), and Google's
Antigravity beside it. It shows how much of each account's quota is used, to be
read in a second. It shows only what OMP and Antigravity report, no forecast.

## What it shows

**In the bar:** the account the OMP chat on screen uses, how full its weekly or
monthly limit is, and its 5h limit: `ember 47% · 5h 79%`. Without such a chat,
only an icon, which turns orange when all accounts are nearly used up and red when
nothing is left. See [Following the chat](#following-the-chat).

**In the card** (rest the pointer on the widget, or click it): one line per
account, from the emptiest to the fullest.

- *Available* is under 90% used on both limits, *Nearly used up* is 90% or more
  or when OMP warns, *Used up* is spent.
- A line gives the account's weekly or monthly limit: the percent used and when
  it resets, with a pie that fills as that time nears. The slim bar under the
  meter is its 5h limit, when one is running. When the 5h limit is what holds
  the account back, the time is that limit's: `5h back in 2h12m`. A model family
  with its own limit (Fable) gets a line of its own only when that limit is used
  up.
- Google AI Ultra has one line for its monthly allowance (`1mo`). Antigravity has
  one for its Gemini models; its separate Claude and GPT quota is left out.
- A blue sign marks quota about to be lost: the weekly or monthly limit is in the
  last 15% of its window and at least 30% is unused. Rest the pointer on it, or
  open the account, to read how much and when.
- A small arrow after the name means that a saved reset can be used now.
- Click an account to see its other limits and its saved resets.
- The switch at the end of a line pauses the account: OMP then uses it last.

With more accounts than fit, the last ones are counted instead of listed. If a
reading fails, the card keeps the last good one and says how old it is and why.
When only Antigravity's fails, its line keeps its last one for 15 minutes and
then says that there is no reading. When `agy` is signed out, it says so at
once. Open the line to read why.

## Pausing an account

OMP has no on and off for an account, so a pause is one of its account rules: all
of the quota held in reserve, at the lowest priority. OMP then takes every account
with quota to spare first. Once only accounts over 90% used are left, a paused one
can still be taken before one whose 5h limit is nearly full, and it is used when
all others are used up.

New sessions follow at once. Open ones follow on their next request, unless only
nearly used up accounts are left or the account was chosen by hand for that
session.

The rule is written to `auth.accountPolicies` in OMP's settings on the host, and
counts for the sessions that run there. Resuming removes it, or puts back the rule
of your own that it replaced. There is no switch for a provider with a single
account, nor for a login that its address and organisation do not name alone.

To undo every account rule by hand, yours included:

```sh
omp config set auth.accountPolicies '[]'
```

## Saved resets

A saved reset is a credit that clears some limits early. The opened account
lists each one: what it clears, when it expires, and whether it can be used
now.

**Using one cannot be undone.** *Use reset* only asks; *Use it* on the same line
then runs `omp usage reset` for that reset on the host. The question goes away
after 15 seconds, or when you close the account. This plugin never
uses a reset by itself. When OMP cannot confirm what happened, the card says so
and does not offer that reset again until a newer reading shows that nothing
changed.

OMP looks the account's resets up before it spends one, and Anthropic often turns
that down. The card then says that the reset was not used, and you can try again
after a minute. It never tries again by itself.

## Install

You need `omp`, signed in, on the host running the Tern session daemon. Then:

```sh
tern plugin install github.com/atyrode/tern-omp-quota
```

Open the command palette, choose **Edit widgets…** and add **OMP Quota**. Add
**Flexible space** before it to push it to the right.

When the window runs on another computer than the host, install the plugin on
both: the host reads the quotas, and the window tells it when you switch panes.

Antigravity's line needs its CLI, `agy`, signed in on the same host. Without
`agy` the rest works the same. Reading its usage spends no quota. On a host that
has a session bus but no keyring, a login made without the bus counts too.

The host reads usage when the plugin loads and about every two minutes after.

## Following the chat

OMP does not tell which account a chat uses, so the chat has to note it. For each
pane, an OMP extension keeps one file on the host:

```
${XDG_STATE_HOME:-~/.local/state}/omp-quota/panes/<TERN_PANE>.json
{"provider":"anthropic","credentialId":7,"pid":1234}
```

`credentialId` is the number `omp usage --json` gives as `metadata.credentialId`:
the login that signed the chat's latest answer. `pid` is the chat's process. The
extension removes the file when the chat ends, and the plugin removes those of
chats that were killed. Without these files the bar stays an icon and the card
works the same.

Every window gets the same bar, so it also stays an icon while several windows
with their own sessions are open, or while a window shows another host. To know
the latter, it needs the plugin on the window's computer too.

## Development

Run from a checkout on the Tern host:

```sh
tern plugin link "$PWD"     # use this checkout
tern plugin unlink omp-quota  # remove it and stop polling
```

- `quota.luau` runs `omp` and `agy` and parses their answers.
- `model.luau` finds each account's limits and its group.
- `widget.luau` and `card.css` draw the bar and the card.
- `chat.luau` finds the login the chat on screen uses, with `shown.sh`, which asks
  Tern what it shows.
- `host.luau` schedules the readings; `window.luau` tells it when another pane
  comes on screen.

## Tests

```sh
tests/unit.sh
tests/render.sh /tmp/omp-quota-shots
```

The first needs `luau` and runs the real modules against a stand-in for Tern.
The second renders every `tests/*.txt` state offscreen, light and dark, with
made-up accounts from `tests/fixtures`. It needs `tern`, `jq` and a Vulkan
driver (Mesa's software one will do). The stand-ins `tests/bin/omp` and
`tests/bin/agy` answer instead of the real ones and never spend a reset. To
render one state:

```sh
tests/render.sh /tmp/omp-quota-shots . tests/open.txt
```

To try the bar with real chats, give `tests/chain.sh` the OMP extension that
keeps the notes. It starts a Tern of its own and sends one short prompt to
Anthropic and one to OpenAI, so it uses a little quota. It needs Linux, `tern`,
`jq` and `omp`, signed in to both:

```sh
tests/chain.sh path/to/account.ts
```
