# OMP Quota for Tern

A status bar widget for people who use several Anthropic and OpenAI accounts
through [OMP](https://github.com/can1357/oh-my-pi). It answers two questions:
what can I still use, and what is about to stop?

## What it shows

**In the bar:** how many accounts are ready and which one runs out first, for
example `1 ready · ember about 2h left`. With an account pinned, it shows that
account instead: the limit that stops it first, the percent **used**, the time
that matters and a thin meter of the same percent.

**In the card** (rest the pointer on the widget, or click it):

- A headline: how many accounts are ready, what runs out first, and which
  accounts could use a saved reset now.
- **Now:** one line per account, under *Running out*, *Ready*, *Used up* and
  *No reading*. A line gives the limit that stops the account first (5h, 7d or
  30d), a meter of the percent used with a mark at the share of time already
  passed, and one time: how long it will last, when it resets or when it comes
  back. A fill past the mark is being spent faster than the time passes.
  A model family with its own limit (Fable) gets a line of its own only when
  that limit is used up.
- Click an account to see all its limits and saved resets, and to pin it to the
  bar. Pins apply to the host and its attached clients. An account whose
  identity is ambiguous cannot be pinned.
- **Past week:** the share of the weekly or monthly limits spent on each of the
  last seven days, per provider and per account. `100%` is one full limit. 5h
  and model-family limits are not counted. Hover a bar for its figure.
- At the foot: signed-out logins and the age of the reading.

When there are many accounts, the card counts some of them in one line instead
of listing them, ready accounts first, and always lists the opened and the
pinned one. It has no way to list the counted ones.

If a reading fails, the card keeps the last good one and says how old it is and
why.

## How the estimate works, and its limits

"About 2h left" is an estimate, never a promise. It is shown only when an
account would run out before its limit resets.

- **5h and 7d limits:** it assumes the rest of the window is spent at the same
  average pace as the part since its last reset. It says nothing until 5% of the
  window has passed, or, below 90% used, while use is within 5 points of the
  time passed.
- **30d limits:** it uses the average pace of the readings OMP recorded over the
  last seven days, since the last reset among them. It needs at least one day
  of them and 2% spent.

A burst of work, a quiet night or a change of model all make it wrong. An
account that is at least 90% used is listed under *Running out* even without an
estimate.

## Saved resets

A saved reset is a credit that clears some limits early. The opened account
lists each one: what it clears, when it expires, and whether it can be used
now.

**Using one cannot be undone.** *Use reset* only asks; *Use it* on the same line
then runs `omp usage reset` for that reset on the host. The question goes away
after 15 seconds, or when you close the account or change tab. This plugin never
uses a reset by itself. When OMP cannot confirm what happened, the card says so
and does not offer that reset again until a newer reading shows that nothing
changed.

## Install

You need `omp`, signed in, on the host running the Tern session daemon. Then:

```sh
tern plugin install github.com/atyrode/tern-omp-quota
```

Open the command palette, choose **Edit widgets…** and add **OMP Quota**. Add
**Flexible space** before it to push it to the right. Only the host plugin is
needed: no desktop companion, SSH configuration or OMP extension.

The host reads usage when the plugin loads and about every two minutes after,
and the recorded history at most every 15 minutes.

## Development

Run from a checkout on the Tern host:

```sh
tern plugin link "$PWD"     # use this checkout
tern plugin unlink omp-quota  # remove it and stop polling
```

- `quota.luau` runs `omp` and parses its answers.
- `model.luau` works out what each account can still do.
- `widget.luau` and `card.css` draw the bar and the card.
- `host.luau` schedules the readings.

## Tests

```sh
tests/unit.sh
tests/render.sh /tmp/omp-quota-shots
```

The first needs `luau` and runs the real modules against a stand-in for Tern. The second renders every `tests/*.txt` state offscreen, light and dark,
with made-up accounts from `tests/fixtures`. It needs `tern`, `jq` and a Vulkan
driver (Mesa's software one will do). The stand-in `tests/bin/omp` answers
instead of the real one and never spends a reset. To render one state:

```sh
tests/render.sh /tmp/omp-quota-shots . tests/open.txt
```
