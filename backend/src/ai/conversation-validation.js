import { normalizeSearchCondition } from '../search-service.js';

export const CONVERSATION_INTENTS = Object.freeze([
  'greeting', 'help', 'search_product', 'sell_product', 'continue_conversation',
  'contact_seller', 'mark_sold', 'cancel', 'unknown',
]);

const SEARCH_REQUEST_PATTERN =
  /\b(?:find\s+me|find\s+(?:a|an|some|any)|search\s+for|looking\s+to\s+buy|want\s+to\s+buy|need\s+to\s+buy|looking\s+for\s+(?:a|an|some|any|used|second[- ]hand|new|cheap)|show\s+me\s+(?:a|an|some|any|used|second[- ]hand|new|cheap))\b/i;

export function isExplicitProductSearch(message) {
  return typeof message === 'string' && SEARCH_REQUEST_PATTERN.test(message);
}

/** Validate and canonicalize untrusted provider output before routing it. */
export function validateConversationResult(result, message, context = {}) {
  if (!result || typeof result !== 'object' || !CONVERSATION_INTENTS.includes(result.intent)) return null;
  if (!Number.isFinite(result.confidence) || result.confidence < 0 || result.confidence > 1) return null;

  const extracted = result.extracted;
  if (!extracted || typeof extracted !== 'object' || Array.isArray(extracted)) return null;
  
  const fields = ['category', 'budget_max', 'location', 'condition'];
  if (!fields.every(field => Object.hasOwn(extracted, field))) return null;

  if (
    !nullableString(extracted.category) ||
    !nullableString(extracted.location) ||
    !nullableString(extracted.condition)
  ) return null;

  if (
    extracted.budget_max !== null &&
    (
      typeof extracted.budget_max !== 'number' ||
      !Number.isFinite(extracted.budget_max) ||
      extracted.budget_max < 0
    )
  ) return null;

  if (
    typeof extracted.category === 'string' &&
    (CONVERSATION_INTENTS.includes(extracted.category.toLowerCase()) ||
      /^(?:new|used|second[- ]hand|pre[- ]owned)$/i.test(extracted.category.trim()))
  ) return null;

  if (isExplicitProductSearch(message) && result.intent !== 'search_product') {
    return null;
  }

  const groundingText = `${message ?? ''} ${JSON.stringify(context)}`.toLowerCase();
  if (extracted.category !== null && !isGroundedCategory(extracted.category, groundingText)) return null;
  if (extracted.location !== null && !isGroundedPhrase(extracted.location, groundingText)) return null;
  if (extracted.budget_max !== null && !containsNumber(groundingText, extracted.budget_max)) return null;

  const statusOnlyCondition = typeof extracted.condition === 'string'
    && /^(?:used|second[- ]hand|pre[- ]owned)$/i.test(extracted.condition.trim());

  const condition = extracted.condition === null || statusOnlyCondition
    ? null
    : normalizeSearchCondition(extracted.condition);

  if (extracted.condition !== null && condition === null && !statusOnlyCondition) {
    return null;
  }
  if (condition !== null && !isGroundedCondition(condition, groundingText)) return null;

  return {
    ...result,
    extracted: {
      ...extracted,
      condition,
    },
  };
}

function isGroundedCategory(category, text) {
  const normalized = category.toLowerCase().trim();
  if (isGroundedPhrase(normalized, text)) return true;
  const aliases = {
    smartphone: ['phone', 'mobile', 'cellphone'],
    phone: ['smartphone', 'mobile', 'cellphone'],
    television: ['tv'],
    tv: ['television'],
    refrigerator: ['fridge'],
    fridge: ['refrigerator'],
    couch: ['sofa'],
    sofa: ['couch'],
    automobile: ['car'],
    car: ['automobile'],
    'washing machine': ['washer'],
    washer: ['washing machine'],
  };
  return (aliases[normalized] ?? []).some(alias => isGroundedPhrase(alias, text));
}

function isGroundedPhrase(value, text) {
  const words = value.toLowerCase().match(/[a-z0-9]+/g) ?? [];
  return words.length > 0 && words.every(word => new RegExp(`\\b${escapeRegExp(word)}\\b`, 'i').test(text));
}

function containsNumber(text, expected) {
  return [...text.matchAll(/\d+(?:,\d{3})*(?:\.\d+)?/g)]
    .some(match => Number(match[0].replaceAll(',', '')) === expected);
}

function isGroundedCondition(condition, text) {
  const patterns = {
    New: /\b(?:brand[ -])?new\b/i,
    'Like-New': /\blike[ -]new\b/i,
    Fair: /\bfair\b/i,
    'Needs Repair': /\bneeds? repair\b/i,
  };
  return patterns[condition]?.test(text) ?? false;
}

function escapeRegExp(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function nullableString(value) {
  return value === null || typeof value === 'string';
}
