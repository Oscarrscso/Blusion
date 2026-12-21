import Foundation
import StremioKit

/// Takes a Rotten Tomatoes or Metacritic search on to the matching title's audience or user reviews, inside the existing WebKit page. It
/// makes no API requests and draws nothing: the site's own page is shown.
enum ReviewPageReader {
    static func supports(_ site: ReviewSite) -> Bool { site == .rottenTomatoes || site == .metacritic }

    static func script(for site: ReviewSite, item: MetaPreview) -> String {
        guard supports(site) else { return "" }
        var options: [String: Any] = ["site": site.rawValue, "title": item.name, "kind": item.type == "movie" ? "movie" : "tv"]
        if let year = item.releaseInfo.flatMap({ Int($0.prefix(4)) }) { options["year"] = year }
        guard let data = try? JSONSerialization.data(withJSONObject: options, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return template.replacingOccurrences(of: "__BLUSION_OPTIONS__", with: json)
    }

    // Raw JavaScript keeps its regexes literal. Options are JSON-encoded, including titles containing quotes, accents or newlines.
    // The observer has a hard deadline and only reads a bounded number of results. There is no automatic pagination or polling.
    // swiftlint:disable line_length
    private static let template = #"""
    (function (options) {
      'use strict'
      const rt = options.site === 'rottenTomatoes'
      const hostname = rt ? 'rottentomatoes.com' : 'metacritic.com'
      if (location.hostname !== hostname && location.hostname !== 'www.' + hostname) return
      const normalize = value => String(value || '').normalize('NFKD').replace(/\p{M}/gu, '').toLowerCase().replace(/[^\p{L}\p{N}]/gu, '')
      const expected = normalize(options.title)
      const cleanTitle = value => String(value || '').replace(/^\d+[.)]\s+/, '').split('|')[0]
        .replace(/\s*-\s*Metacritic\s*$/i, '').replace(/\s+(?:audience |user |critic )?reviews\s*$/i, '')
        .replace(/\s*[\[(](?:18|19|20)\d{2}[\])]\s*$/, '').replace(/\s+(?:18|19|20)\d{2}\s*$/, '').trim()
      const titlePath = rt ? /^\/(m|tv)\/[^/]+\/?$/ : /^\/(movie|tv)\/[^/]+\/?$/
      const reviewPath = rt ? /^\/(m|tv)\/[^/]+(?:\/s\d+)?\/reviews(?:\/[^/]+)?\/?$/ : /^\/(movie|tv)\/[^/]+\/(?:user|critic)-reviews\/?$/
      const started = performance.now()
      let observer, debounce, identityWait, deadline, stopped = false
      const safeURL = value => {
        if (typeof value !== 'string' || !value.trim()) return null
        try {
          const url = new URL(value, location.href)
          return /^https?:$/.test(url.protocol) ? url : null
        } catch (_) { return null }
      }
      const onSite = url => url && url.origin === location.origin
      const go = url => {
        if (!onSite(url) || url.href === location.href) return false
        // A review page that redirects back to the title must not form a navigation loop.
        try {
          const key = 'blusion.review.routes.' + options.site + '.' + expected + '.' + (options.year || '')
          const visited = JSON.parse(sessionStorage.getItem(key) || '[]')
          if (!Array.isArray(visited) || visited.length >= 3 || visited.includes(url.href)) return false
          sessionStorage.setItem(key, JSON.stringify(visited.concat(url.href)))
        } catch (_) { return false }
        stop()
        location.replace(url.href)
        return true
      }
      // Includes open Web Component roots; closed roots stay untouched.
      const roots = node => {
        const found = node.shadowRoot ? [node, node.shadowRoot] : [node]
        for (let i = 0; i < found.length && found.length < 24; i++) {
          for (const element of Array.from(found[i].querySelectorAll('*')).slice(0, 2500)) {
            if (element.shadowRoot && found.length < 24) found.push(element.shadowRoot)
          }
        }
        return found
      }
      const select = (node, selector) => roots(node).flatMap(root => Array.from(root.querySelectorAll(selector))).slice(0, 80)
      const text = (node, selector) => {
        const match = select(node, selector)[0]
        return match ? String(match.textContent || '').trim() : ''
      }
      const resolveSearch = () => {
        if (!/^\/search(?:\/|$)/.test(location.pathname)) return false
        const candidates = new Map()
        for (const anchor of select(document, 'a[href*="/m/"], a[href*="/tv/"], a[href*="/movie/"], rt-link[href]')) {
          const url = safeURL(anchor.getAttribute('href'))
          if (!onSite(url) || !titlePath.test(url.pathname)) continue
          const kind = url.pathname.split('/')[1]
          if (kind !== (rt && options.kind === 'movie' ? 'm' : options.kind)) continue
          const card = anchor.closest('search-page-result, search-page-media-row, .search-page-media-row, .c-finderProductCard, article, li') || anchor.parentElement
          if (!card) continue
          const names = [anchor.textContent, anchor.getAttribute('aria-label'), text(card,
            '[data-qa="info-name"], [slot="title"], .c-finderProductCard_title, [data-testid="title"], h2, h3')]
          if (!names.some(name => normalize(cleanTitle(name)) === expected)) continue
          const years = String(card.textContent || '').match(/(?<!\d)(?:18|19|20)\d{2}(?!\d)/g) || []
          for (const node of [card, ...select(card, '[releaseyear], [release-year], [data-year], [year]')]) {
            for (const attr of ['releaseyear', 'release-year', 'data-year', 'year']) {
              const year = node.getAttribute(attr)
              if (year) years.push(year)
            }
          }
          if (options.year && years.length && !years.includes(String(options.year))) continue
          const rank = options.year && years.includes(String(options.year)) ? 2 : 1
          const previous = candidates.get(url.href)
          if (!previous || previous.rank < rank) candidates.set(url.href, { url, rank })
        }
        const ranked = Array.from(candidates.values()).sort((a, b) => b.rank - a.rank)
        if (!ranked.length || (ranked[1] && ranked[0].rank === ranked[1].rank)) return false
        // Give a dynamically loaded result time to receive its year before accepting a unique title without a year.
        if (options.year && ranked[0].rank === 1 && performance.now() - started < 2500) return false
        const path = ranked[0].url.pathname.replace(/\/$/, '')
        // Metacritic goes straight to the title's user reviews, a film's or a show's alike.
        if (!rt) return go(new URL(path + '/user-reviews/', location.origin))
        // Rotten Tomatoes goes straight to a film's audience reviews, one page fewer. A show goes through its own page's audience link.
        return go(options.kind === 'movie' ? new URL(path + '/reviews/all-audience', location.origin) : ranked[0].url)
      }
      const pageMatches = () => {
        const kind = location.pathname.split('/')[1]
        if (kind !== (rt && options.kind === 'movie' ? 'm' : options.kind)) return false
        const names = [document.title, document.querySelector('meta[property="og:title"]')?.content,
          text(document, '.reviews-container h2, .c-productHero_title, .c-productSubpageHeader_title, [data-qa="score-panel-title"], h1')]
        if (!names.some(name => normalize(cleanTitle(name)) === expected)) return false
        const years = []
        for (const script of select(document, 'script[data-json="props"], script[type="application/ld+json"]')) {
          if (script.textContent.length > 1000000) continue
          try {
            const value = JSON.parse(script.textContent)
            if (value.media?.releaseYear) years.push(Number(value.media.releaseYear))
            for (const item of Array.isArray(value) ? value : value['@graph'] || [value]) {
              if (normalize(item.name) === expected && /Movie|TVSeries/.test(String(item['@type']))) {
                const year = String(item.datePublished || '').match(/^(\d{4})/)
                if (year) years.push(Number(year[1]))
              }
            }
          } catch (_) { /* Identity can still be checked from the visible title. */ }
        }
        return !options.year || !years.length || years.includes(options.year)
      }
      const openReviews = () => {
        if (!titlePath.test(location.pathname) || !pageMatches()) return false
        const base = location.pathname.replace(/\/$/, '')
        const links = select(document, 'a[href*="reviews"], rt-link[href*="reviews"]').map(anchor => ({ anchor, url: safeURL(anchor.getAttribute('href')) }))
        const audience = links.find(({ anchor, url }) => onSite(url) && url.pathname.startsWith(base + '/') && reviewPath.test(url.pathname) &&
          (/audience|user/i.test(anchor.textContent || '') || /all-audience|user-reviews/.test(url.pathname) || url.searchParams.get('type') === 'user'))
        // The slug is from the selected, validated page, never guessed from the movie name.
        return go(audience?.url || new URL(base + (rt ? '/reviews/all-audience' : '/user-reviews/'), location.origin))
      }
      const inspect = () => {
        if (stopped || resolveSearch() || openReviews()) return
        if (reviewPath.test(location.pathname)) stop()
      }
      function stop() {
        stopped = true
        observer?.disconnect()
        clearTimeout(debounce)
        clearTimeout(identityWait)
        clearTimeout(deadline)
      }
      observer = new MutationObserver(() => {
        clearTimeout(debounce)
        debounce = setTimeout(inspect, 350)
      })
      observer.observe(document.documentElement, { childList:true, subtree:true })
      identityWait = setTimeout(inspect, 2600)
      deadline = setTimeout(() => { inspect(); stop() }, 15000)
      window.addEventListener('pagehide', stop, { once:true })
      inspect()
    })(__BLUSION_OPTIONS__)
    """#
    // swiftlint:enable line_length
}
