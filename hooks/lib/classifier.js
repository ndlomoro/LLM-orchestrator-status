'use strict';

// Routing classifier — pure, dependency-free, no I/O.
//
// Two entry points:
//   classify(description)            -> { tier, confidence, scores, reasons }
//   decide(description, requested)   -> { action, model, tier, confidence, reason }
//
// `classify` scores a task description against keyword lists and picks a tier.
// `decide` applies the routing policy on top of a classification: it agrees,
// rewrites, or passes through — with a DOWNGRADE GUARD so a weak signal can
// never silently demote a more-capable model.
//
// Design decisions (see PRD):
//   - Word-boundary matching (\bKW s?\b) instead of substring .includes(), so
//     "add address validation" doesn't fire on "add" inside "address" and
//     "resort the list" doesn't fire on "sort" inside "resort".
//   - Length is a TIEBREAKER between otherwise-equal tiers, not an additive
//     vote toward opus.
//   - Downgrading from the caller's requested tier requires a higher confidence
//     floor AND >=2 keyword hits; upgrades / same-tier keep the lower bar.

const KEYWORDS = {
  haiku: [
    'find', 'search', 'list', 'show', 'lookup', 'grep', 'rename', 'format',
    'add log', 'add print', 'typo', 'comment out', 'add comment', 'sort',
    'count', 'where is', 'what file', 'small fix',
  ],
  sonnet: [
    'implement', 'add', 'create', 'build', 'write', 'extract', 'convert',
    'test', 'review', 'check', 'verify', 'fix bug', 'update', 'modify',
    'replace', 'integrate', 'wire up', 'mirror', 'scaffold',
  ],
  opus: [
    'architect', 'design', 'debug', 'refactor', 'investigate', 'audit',
    'optimize', 'analyze', 'plan', 'troubleshoot', 'why is', 'explain',
    'compare', 'evaluate', 'security', 'race condition', 'deadlock',
    'memory leak', 'performance', 'root cause',
  ],
};

const TIERS = ['haiku', 'sonnet', 'opus'];
const RANK = { haiku: 1, sonnet: 2, opus: 3 };

// Tunables.
const CONF_FLOOR = 0.5;          // minimum confidence to act on a recommendation
const DOWNGRADE_CONF = 0.7;      // higher bar required to downgrade from requested tier
const DOWNGRADE_MIN_SCORE = 2;   // and at least this many keyword hits
const LENGTH_TIEBREAK = 200;     // chars: above this, ties break toward the higher tier

function escapeRegex(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

// Whole-word (optionally plural) match. Built per-call; keyword lists are small.
function matchKeyword(text, kw) {
  const re = new RegExp('\\b' + escapeRegex(kw) + 's?\\b', 'i');
  return re.test(text);
}

// Normalize an arbitrary model identifier (e.g. "claude-opus-4-8", "sonnet")
// to a tier name, or null if it doesn't map to a known tier.
function normalizeTier(model) {
  if (!model || typeof model !== 'string') return null;
  const m = model.toLowerCase();
  if (m.includes('haiku')) return 'haiku';
  if (m.includes('sonnet')) return 'sonnet';
  if (m.includes('opus')) return 'opus';
  return null;
}

// Pick the winning tier from scores, using length only to break exact ties.
function pickBest(scores, length) {
  let max = -1;
  for (const t of TIERS) if (scores[t] > max) max = scores[t];
  const tied = TIERS.filter(t => scores[t] === max);
  if (tied.length === 1) return tied[0];
  // Tie: long descriptions lean to the more-capable tier, short ones to the
  // less-capable. (Tiebreaker only — does not change the scores themselves.)
  const sorted = tied.slice().sort((a, b) => RANK[a] - RANK[b]);
  return length > LENGTH_TIEBREAK ? sorted[sorted.length - 1] : sorted[0];
}

function classify(description) {
  const text = String(description == null ? '' : description);
  const scores = { haiku: 0, sonnet: 0, opus: 0 };
  const reasons = [];

  for (const tier of TIERS) {
    for (const kw of KEYWORDS[tier]) {
      if (matchKeyword(text, kw)) {
        scores[tier]++;
        reasons.push(`${tier}:${kw}`);
      }
    }
  }

  const total = scores.haiku + scores.sonnet + scores.opus;
  if (total === 0) {
    return { tier: null, confidence: 0, scores, reasons };
  }

  const tier = pickBest(scores, text.length);
  const confidence = Math.min(0.95, CONF_FLOOR + (scores[tier] / total) * 0.5);
  return { tier, confidence, scores, reasons };
}

// Apply routing policy. Returns one of:
//   { action: 'AGREE',       model, tier, confidence, reason }
//   { action: 'REWRITE',     model, tier, confidence, reason }
//   { action: 'PASSTHROUGH', model: requested, tier, confidence, reason }
function decide(description, requested) {
  const cls = classify(description);
  const reqTier = normalizeTier(requested);

  if (cls.tier === null) {
    return passthrough(requested, cls, 'no-signal');
  }
  if (cls.confidence <= CONF_FLOOR) {
    return passthrough(requested, cls, 'low-confidence');
  }
  // Unknown / unmapped requested model: never touch it — we can't reason about
  // whether our recommendation is an upgrade or a downgrade.
  if (reqTier === null) {
    return passthrough(requested, cls, 'unknown-requested-model');
  }

  if (cls.tier === reqTier) {
    return {
      action: 'AGREE', model: requested, tier: cls.tier,
      confidence: cls.confidence, reason: 'confirmed', reasons: cls.reasons,
    };
  }

  const isDowngrade = RANK[cls.tier] < RANK[reqTier];
  if (isDowngrade) {
    const enoughConf = cls.confidence >= DOWNGRADE_CONF;
    const enoughHits = cls.scores[cls.tier] >= DOWNGRADE_MIN_SCORE;
    if (!enoughConf || !enoughHits) {
      return passthrough(requested, cls, 'downgrade-guard');
    }
  }

  return {
    action: 'REWRITE', model: cls.tier, tier: cls.tier,
    confidence: cls.confidence,
    reason: isDowngrade ? 'downgrade-allowed' : 'upgrade',
    reasons: cls.reasons,
  };
}

function passthrough(requested, cls, reason) {
  return {
    action: 'PASSTHROUGH', model: requested, tier: cls.tier,
    confidence: cls.confidence, reason, reasons: cls.reasons,
  };
}

module.exports = {
  classify,
  decide,
  normalizeTier,
  KEYWORDS,
  RANK,
  // exported for tests / tuning visibility
  _tunables: { CONF_FLOOR, DOWNGRADE_CONF, DOWNGRADE_MIN_SCORE, LENGTH_TIEBREAK },
};
