# A week of readings for the crowded accounts, one every four hours.
[ ["aspen", 0.62], ["basil", 0.97], ["clove", 1], ["dill", 0.31], ["elder", 0.12], ["fennel", 0.55], ["garlic", 0.93],
  ["hazel", 0.80], ["iris", 1], ["juniper", 0.04], ["kelp", 0.22], ["laurel", 0.44], ["mint", 0.18],
  ["nettle", 0.27], ["olive", 0.35], ["poppy", 0.09], ["rue", 0.50], ["sage", 0.02] ] as $all
| { entries: [ $all[:$count] | to_entries[] as $account | $account.value as [$name, $top] | range(41; -1; -1) as $step
    | (if $name | IN("garlic", "iris", "kelp", "olive") then { provider: "openai-codex", limitId: "openai-codex:primary" }
       else { provider: "anthropic", limitId: "anthropic:7d" } end)
    + { recordedAt: ($now - $step * 4 * 3600000), email: ($name + "@example.com"),
        accountKey: ("oauth|account:acct-" + $name + "|email:" + $name + "@example.com"),
        # Work comes in days, on a different one for each account.
        usedFraction: ($top * ([41 - $step - ($account.key % 5) * 4, 0] | max) / (41 - ($account.key % 5) * 4)
          | . * 12 | floor / 12) } ] }
