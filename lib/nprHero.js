export function extractNprHero() {
  function clean(s) {
    return String(s || "")
      .replace(/\u00a0/g, " ")
      .replace(/\s+/g, " ")
      .trim();
  }
  function abs(h) {
    try {
      return new URL(h, "https://www.npr.org").toString();
    } catch {
      return null;
    }
  }
  function isStoryUrl(url) {
    if (!url) return false;
    if (!/^https?:\/\/(www\.)?npr\.org\//i.test(url)) return false;
    if (!/^https?:\/\/(www\.)?npr\.org\/\d{4}\/\d{2}\/\d{2}\//i.test(url)) return false;
    if (/\/(podcasts?|newsletters?|shop|donate|series|sections|programs|music)(\/|$)/i.test(url)) return false;
    return true;
  }
  function isSectionLabel(title) {
    return /^(?:national security|politics|world|business|health|science|climate|culture|music|sports|technology)$/i.test(clean(title));
  }

  // The current homepage uses promo cards in editorial order. The first
  // card's headline can carry an IMAGE analytics label even on the title link.
  for (const link of document.querySelectorAll("main article.c-promo-card .c-promo-card__title a[href]")) {
    const title = clean(link.textContent);
    const url = abs(link.getAttribute("href"));
    if (title && isStoryUrl(url) && !isSectionLabel(title)) {
      return { ok: true, title, url };
    }
  }

  const seen = new Set();
  const anchors = [];
  const selectors = [
    'a[data-metrics-ga4*="homepage_curation_click"][data-metrics-ga4*="curated story"][data-metrics-ga4*="1.1.1-L"][href]',
    'a[data-metrics-ga4*="homepage_curation_click"][data-metrics-ga4*="curated story"][href]',
    ".story-text a[href]",
    "main a[href]",
  ];

  for (const sel of selectors) {
    for (const a of Array.from(document.querySelectorAll(sel))) {
      if (seen.has(a)) continue;
      seen.add(a);
      anchors.push(a);
    }
  }

  const ranked = anchors
    .map((a) => {
      const href = a.getAttribute("href") || "";
      const metrics = String(a.getAttribute("data-metrics-ga4") || "").toLowerCase();
      const url = href ? abs(href) : null;
      const title =
        clean(a.querySelector("h3.title, h3 .title-inner")?.textContent || "") ||
        clean(a.getAttribute("aria-label") || "") ||
        clean(a.textContent || "");

      if (!url || !title || !isStoryUrl(url) || isSectionLabel(title)) return null;

      let score = 0;
      if (metrics.includes("homepage_curation_click")) score += 40;
      if (metrics.includes("curated story")) score += 80;
      if (metrics.includes("1.1.1-l")) score += 120;
      if (a.querySelector("h3.title, h3 .title-inner")) score += 35;
      if (a.closest("h1,h2,h3")) score += 20;
      if (a.closest(".story-wrap,.story-text,article,main")) score += 15;
      if (title.length >= 24 && title.length <= 240) score += 10;
      if (a.closest("header,nav,footer,.menu,.navigation,[data-metrics-category-ga4='recirculation']")) score -= 160;

      return { title, url, score };
    })
    .filter((x) => x && x.score > 0)
    .sort((a, b) => b.score - a.score);

  if (ranked.length) {
    const top = ranked[0];
    return { ok: true, title: top.title, url: top.url };
  }

  return { ok: false, error: "NPR: top story not found" };
}
