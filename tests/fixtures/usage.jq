# Eight accounts in the shape of `omp usage --json`: spent, nearly spent, calm and idle.
def hours(h): $now + (h * 3600000 | floor) + 30000;
def iso(ms): ms / 1000 | floor | todate;
def limit(id; name; window; span; used; h; tier):
  { id: id, label: name,
    scope: { windowId: window, tier: tier, shared: (tier == null) },
    window: { id: window, label: window, durationMs: (span * 3600000), resetsAt: hours(h) },
    amount: { used: (used * 100), limit: 100, remaining: (100 - used * 100),
      usedFraction: used, remainingFraction: (1 - used), unit: "percent" },
    status: (if used >= 1 then "exhausted" elif used >= 0.9 then "warning" else "ok" end) };
def five(used; h): limit("anthropic:5h"; "Claude 5 Hour"; "5h"; 5; used; h; null);
def week(used; h): limit("anthropic:7d"; "Claude 7 Day"; "7d"; 168; used; h; null);
def fable(used; h): limit("anthropic:7d:fable"; "Claude 7 Day (Fable)"; "7d"; 168; used; h; "fable");
def month(used; h): limit("openai-codex:primary"; "30 days"; "30d"; 720; used; h; null);
# A calendar month, which OMP gives no length.
def allowance(used; h):
  { id: "monthly", label: "Monthly allowance", scope: { provider: "google-ai-ultra", windowId: "monthly" },
    window: { id: "monthly", label: "Monthly", resetsAt: hours(h) }, amount: { usedFraction: used },
    status: (if used >= 1 then "exhausted" else "ok" end) };
def account(provider; name; credential; limits; resets):
  { provider: provider, fetchedAt: ($now - 40000), limits: limits,
    metadata: { email: (name + "@example.com"), accountId: ("acct-" + name), orgId: ("org-" + name), credentialId: credential } }
  + (if resets == 0 then {} else { resetCredits: { availableCount: resets, redeemableCount: 1,
      credits: [range(resets) | { id: "credit-\(.)", remainingCount: 1, status: "available", usable: (. == 0),
        # The second of two clears less than the first, as OMP reports them.
        clears: (if . == 0 then ["anthropic:5h", "anthropic:7d", "anthropic:7d:fable"] else ["anthropic:5h", "anthropic:7d:fable"] end),
        expiresAt: iso(hours(72 * 24 - 1)) }] } } end);
{ generatedAt: $now,
  reports: [
    account("anthropic"; "harborlab.skylight"; 11; [week(0.96; 49), fable(0; 49)]; 0),
    account("anthropic"; "birch"; 12; [week(0.99; 8.27), fable(0; 8.27)]; 0),
    account("anthropic"; "cedar"; 13; [five(0.01; 4.27), week(0.10; 162), fable(0; 162)]; 0),
    account("anthropic"; "delta"; 14; [week(0.68; 151), fable(0; 151)]; 1),
    account("anthropic"; "ember"; 15; [five(0.43; 3.44), week(0.07; 90), fable(0; 90)]; 2),
    account("openai-codex"; "fjord.and.meadow"; 16; [month(0.85; 542)]; 0),
    account("openai-codex"; "grove"; 17; [month(1; 519)]; 0),
    account("google-ai-ultra"; "lagoon"; 18; [allowance(1; 80)]; 0) ],
  accountsWithoutUsage: [],
  disabledCredentials: [
    { id: 7, provider: "openai-codex", type: "oauth", email: "heron@example.com",
      cause: "oauth refresh failed", disabledAtMs: ($now - 86400000) } ] }
