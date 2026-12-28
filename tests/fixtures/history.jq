# A week of hourly readings in the shape of `omp usage --history --json`.
def reading(name; id; title; h; used):
  { recordedAt: ($now - h * 3600000), provider: (id | split(":")[0]), email: (name + "@example.com"),
    accountId: ("acct-" + name),
    accountKey: ("oauth|account:acct-" + name + "|email:" + name + "@example.com"), limitId: id, label: title, usedFraction: used,
    status: (if used >= 1 then "exhausted" elif used >= 0.9 then "warning" else "ok" end) };
# Work comes in days: a slow night, a busy afternoon.
def ramp(h; span; top): ([0, ([1, (span - h) / span] | min)] | max) as $x
  | top * ($x * 0.7 + 0.3 * ($x * 7 | floor) / 7);
{ generatedAt: $now, sinceMs: ($now - 604800000), entries: [
  range(167; -1; -1) as $h
  | reading("harborlab.skylight"; "anthropic:7d"; "Claude 7 Day"; $h; if $h > 119 then 0.88 else ramp($h; 119; 0.96) end),
    reading("birch"; "anthropic:7d"; "Claude 7 Day"; $h; if $h > 159 then 1 else ramp($h; 159; 0.99) end),
    reading("cedar"; "anthropic:7d"; "Claude 7 Day"; $h; if $h > 6 then 0.74 else ramp($h; 6; 0.10) end),
    reading("delta"; "anthropic:7d"; "Claude 7 Day"; $h; if $h > 17 then 0.52 else ramp($h; 17; 0.68) end),
    reading("ember"; "anthropic:7d"; "Claude 7 Day"; $h; if $h > 78 then 0.35 else ramp($h; 78; 0.07) end),
    reading("fjord.and.meadow"; "openai-codex:primary"; "30 days"; $h; 0.2 + ramp($h; 160; 0.65)),
    reading("grove"; "openai-codex:primary"; "30 days"; $h; [1, 0.3 + ramp($h; 160; 1)] | min) ] }
