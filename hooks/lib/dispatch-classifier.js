'use strict';

// Dispatch-worthiness classifier — pure, dependency-free, no I/O.
//
//   classifyDispatch(prompt) -> { candidate, confidence, reasons, fileCount }
//
// A prompt is a dispatch candidate when it has a delegable-work verb AND a
// structural signal (multiple files / an explicit collection / a numeric
// multiplicity) AND no suppressing term (exploratory / conversational work
// Claude should keep inline). Mirrors the style of ./classifier.js.

const FIRE_VERBS = [
  'port', 'convert', 'migrate', 'scaffold', 'generate', 'rewrite',
  'translate', 'bulk', 'boilerplate', 'transcribe', 'reformat',
];

const STRUCTURAL_PHRASES = [
  'these files', 'each of', 'all the', 'across the', 'every file',
  'the following files',
];

const SUPPRESS = [
  'why', 'debug', 'investigate', 'design', 'explain',
  'figure out', 'help me', 'should i', 'what is', 'how do',
];

// "3 utils", "12 files" — a numeral >= 2 immediately before a word.
const MULTIPLICITY = /\b(?:[2-9]|\d{2,})\s+\w+/;

function escapeRegex(s) {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function hasWord(text, kw) {
  return new RegExp('\\b' + escapeRegex(kw) + '\\b', 'i').test(text);
}

function hasPhrase(text, phrase) {
  return text.toLowerCase().includes(phrase);
}

// Count whitespace tokens that look like a file path: contain a '/' or end in
// a short extension. Trailing/leading punctuation is stripped first.
function countFilePaths(text) {
  let n = 0;
  for (const tok of String(text).split(/\s+/)) {
    const clean = tok.replace(/^['"(<]+/, '').replace(/[,;:'")>]+$/, '');
    if (!clean) continue;
    if (clean.includes('/') || /[\w.-]+\.[a-z0-9]{1,5}$/i.test(clean)) n++;
  }
  return n;
}

function classifyDispatch(prompt) {
  const text = String(prompt == null ? '' : prompt);
  const reasons = [];

  const fireHits = FIRE_VERBS.filter(v => hasWord(text, v));
  fireHits.forEach(v => reasons.push('verb:' + v));

  const fileCount = countFilePaths(text);
  if (fileCount >= 2) reasons.push('files:' + fileCount);

  const phraseHits = STRUCTURAL_PHRASES.filter(p => hasPhrase(text, p));
  phraseHits.forEach(p => reasons.push('phrase:' + p));

  const multiplicity = MULTIPLICITY.test(text);
  if (multiplicity) reasons.push('count:multiple');

  const suppressHits = SUPPRESS.filter(s =>
    s.includes(' ') ? hasPhrase(text, s) : hasWord(text, s));
  suppressHits.forEach(s => reasons.push('suppress:' + s));

  const hasFire = fireHits.length > 0;
  const hasStructural = fileCount >= 2 || phraseHits.length > 0 || multiplicity;
  const hasSuppress = suppressHits.length > 0;

  const candidate = hasFire && hasStructural && !hasSuppress;

  const pos = fireHits.length + phraseHits.length +
    (fileCount >= 2 ? 1 : 0) + (multiplicity ? 1 : 0);
  const confidence = candidate
    ? Math.min(0.95, 0.5 + (pos / (pos + suppressHits.length + 1)) * 0.5)
    : 0;

  return { candidate, confidence, reasons, fileCount };
}

module.exports = { classifyDispatch, FIRE_VERBS, STRUCTURAL_PHRASES, SUPPRESS };
