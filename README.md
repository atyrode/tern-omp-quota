# OMP Quota for Tern

On the host running the Tern session daemon, make sure `omp` is configured and
Git can access the private `atyrode/tern-omp-quota` repository. Then run:

```sh
tern plugin install github.com/atyrode/tern-omp-quota
```

## Local development

To use a local checkout instead, run from the checkout on the Tern host:

```sh
tern plugin link "$PWD"
```

## Using the widget

On Tern 0.9.29, choose **Edit widgets…** from the command palette and add
**OMP Quota**. Add **Flexible space** before it to push it to the right.
With no account pinned, the status line shows `🟠 Anth.` and `🔵 OAI.` with each
provider's average percentage remaining. The percentages are neutral; the dots
identify the providers. Each known regular 7-day quota bar counts equally. The
average excludes 5-hour and Fable bars as well as unknown readings. Disabled
accounts are omitted everywhere.
Click **OMP Quota** for a wider card with a full-width divider between providers.
Each account lists its usage windows, including Anthropic's Fable window when
reported, with longer meters, percentages used, and reset countdowns, plus any
reported banked credit expiries.
Use **Pin** beside an account to switch to a compact status tile with a pin
symbol, an abbreviated provider name, and a meter for the account's tightest
reported quota window. The meter and percentage show quota **used**, not
remaining, and the tile shows the time until that window resets when reported.
**Unpin** restores the provider overview. Accounts without an unambiguous
identity cannot be pinned. Pins apply to the host and its attached clients.
Only the host plugin is needed: no desktop companion, SSH configuration, or
OMP extension.

The host checks usage on plugin load and refreshes about every two minutes.
To remove a development link and stop polling, run on the Tern host:

```sh
tern plugin unlink omp-quota
```
