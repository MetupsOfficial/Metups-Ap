/** Normalize a Zimbabwean seller number for the wa.me path format. */
export function normalizeSellerWhatsAppPhone(value) {
  let digits = String(value || '').replace(/\D/g, '');
  if (digits.startsWith('00')) digits = digits.slice(2);
  if (digits.startsWith('0')) digits = `263${digits.slice(1)}`;
  if (digits.length === 9) digits = `263${digits}`;
  if (!digits.startsWith('263') || digits.length < 11 || digits.length > 13) return '';
  return digits;
}

export function buildWhatsAppListingContact(phone, product, productUrl) {
  const number = normalizeSellerWhatsAppPhone(phone);
  if (!number) return '';
  const price = product.price != null ? `$${product.price}` : 'price not listed';
  const city = product.city || product.city_name || product.location || 'city not specified';
  const text = `Hi, I saw your ${product.title || 'this listing'} (${price}, ${product.condition || 'condition not specified'}, ${city}) on Metups:\n${productUrl}\nIs this still available?`;
  return `https://wa.me/${number}?text=${encodeURIComponent(text)}`;
}

export function buildMetupsListingUrl(origin, productId, title = '') {
  const base = String(origin || 'https://metups.com').replace(/\/+$/, '');
  const slug = String(title)
    .normalize('NFKD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-|-$/g, '')
    .slice(0, 60)
    .replace(/-$/g, '');
  return `${base}/product/${encodeURIComponent(productId)}${slug ? `-${encodeURIComponent(slug)}` : ''}`;
}
