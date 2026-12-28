# $count accounts in every state, in the shape of `omp usage --json`, and more
# signed-out logins than the foot can name. Names are made up.
def hours(h): $now + (h * 3600000 | floor) + 30000;
def iso(ms): ms / 1000 | floor | todate;
def limit(id; title; span; used; h; tier):
  { id: id, label: title, scope: { tier: tier, shared: (tier == null) },
    window: { durationMs: (span * 3600000), resetsAt: hours(h) },
    amount: { usedFraction: used },
    status: (if used >= 1 then "exhausted" elif used >= 0.9 then "warning" else "ok" end) };
def week(used; h): limit("anthropic:7d"; "Claude 7 Day"; 168; used; h; null);
def fable(used; h): limit("anthropic:7d:fable"; "Claude 7 Day (Fable)"; 168; used; h; "fable");
def month(used; h): limit("openai-codex:primary"; "30 days"; 720; used; h; null);
def account(name; used; h; fableUsed; resets):
  (if name | IN("garlic", "iris", "kelp", "olive") then "openai-codex" else "anthropic" end) as $provider
  | { provider: $provider, fetchedAt: ($now - 40000),
    limits: (if $provider == "anthropic" then [week(used; h), fable(fableUsed; h)] else [month(used; h)] end),
    metadata: { email: (name + "@example.com"), accountId: ("acct-" + name), credentialId: (name | explode | add) } }
  + (if resets == 0 then {} else { resetCredits: { availableCount: resets,
      credits: [range(resets) | { id: "credit-\(.)", remainingCount: 1, status: "available", usable: true,
        clears: ["anthropic:7d", "anthropic:7d:fable"], expiresAt: iso(hours(500)) }] } } end);
# name, used, hours to reset, Fable used, saved resets: the first twelve hold
# every state, the rest are calm.
[ ["aspen", 0.62, 140, 0, 0], ["basil", 0.97, 60, 0, 1], ["clove", 1, 30, 0.4, 1], ["dill", 0.31, 80, 1, 0],
  ["elder", 0.12, 100, 0, 0], ["fennel", 0.55, 40, 0, 0], ["garlic", 0.93, 200, 0, 0], ["hazel", 0.80, 110, 0, 0],
  ["iris", 1, 450, 0, 0], ["juniper", 0.04, 120, 0, 0], ["kelp", 0.22, 300, 0, 0], ["laurel", 0.44, 50, 0, 0],
  ["mint", 0.18, 70, 0, 0], ["nettle", 0.27, 90, 0, 0], ["olive", 0.35, 250, 0, 0], ["poppy", 0.09, 130, 0, 0],
  ["rue", 0.50, 20, 0, 0], ["sage", 0.02, 150, 0, 0] ] as $all
| { reports: [ $all[:$count][] | account(.[0]; .[1]; .[2]; .[3]; .[4]) ],
    accountsWithoutUsage: (if $count > 12 then [{ provider: "anthropic", email: "thyme@example.com", accountId: "acct-thyme" }] else [] end),
    disabledCredentials: ([ "heron", "ibis", "kestrel", "plover", "wagtail" ]
      | map({ provider: "openai-codex", email: (. + "@example.com") })
      + [ { provider: "google-antigravity", email: "curlew@example.com" }, { provider: "github-copilot" } ]) }
