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
Use **Pin** beside an account to show its tightest reported quota window in the
status line. The provider icon sits left of a compact row such as `7d  35%  6d9h`.
If the icon is unavailable, a provider abbreviation identifies the tile instead.
In bar style, a thin meter under the row shows quota **used**, as does the
percentage. The last number counts down to the reset when reported.
**Unpin** restores the provider overview. Accounts without an unambiguous
identity cannot be pinned. Pins apply to the host and its attached clients.
Only the host plugin is needed: no desktop companion, SSH configuration, or
OMP extension.

The host checks usage on plugin load and refreshes about every two minutes.
To remove a development link and stop polling, run on the Tern host:

```sh
tern plugin unlink omp-quota
```
