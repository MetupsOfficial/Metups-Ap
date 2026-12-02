/** Resolve a numeric reply solely against the product IDs retained in this phone's session. */
export function selectSearchResult(message, resultIds = []) {
  if (!/^\d+$/.test(String(message ?? '').trim())) return { matched: false };
  const index = Number(message) - 1;
  return {
    matched: true,
    productId: Number.isInteger(index) && index >= 0 && index < resultIds.length ? resultIds[index] : null,
  };
}

/**
 * Resolve session-bound buyer actions without making a model or database call.
 * REPORT remains available after an exhausted page, where resultIds is rightly
 * empty but the selected listing is still retained in the active search.
 */
export function resolveBuyerSearchStep(message, search = null) {
  if (!search || typeof search !== 'object') return null;

  const selection = selectSearchResult(message, search.resultIds);
  if (selection.matched) return { selection };

  if (/^report$/i.test(String(message ?? '').trim()) && typeof search.selectedProductId === 'string') {
    return { reportProductId: search.selectedProductId };
  }

  return null;
}

/** Build a shareable canonical listing URL from explicit environment configuration. */
export function productShareUrl(publicBaseUrl, productId) {
  const base = String(publicBaseUrl ?? '').replace(/\/+$/, '');
  if (!base) throw new Error('Metups public URL is not configured');
  return `${base}/features/products/product.html?id=${encodeURIComponent(productId)}`;
}

/** A seller has chosen WhatsApp contact by attaching a phone to their profile. */
export function sellerWhatsAppUrl(phone, productTitle, productUrl) {
  const digits = String(phone ?? '').replace(/\D/g, '');
  if (digits.length < 8 || digits.length > 15) return null;
  const linkLine = productUrl ? `\n${productUrl}` : '';
  const message = `Hi, I am interested in your Metups listing: ${String(productTitle ?? 'this item')}.${linkLine}`;
  return `https://wa.me/${digits}?text=${encodeURIComponent(message)}`;
}

/** Removes only buyer-search context, preserving future session-safe fields. */
export function clearBuyerSearchContext(context = {}) {
  const { search: _search, searchDraft: _searchDraft, ...remaining } = context;
  return remaining;
}
