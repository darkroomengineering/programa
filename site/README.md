# Programa landing site

Run `bun dev` in this directory and open `http://programa.localhost:4187/`. Run
`bun run build` for the static artifact and `bun test` to check its routes,
metadata and asset references.

Edit the HTML in `pages/` and CSS in `public/styles.css`. The homepage embeds
that stylesheet at build time so rendering needs no second request for CSS.
Keep the stylesheet link in `pages/index.html` as the insertion point. The build produces
Markdown from the same page content and preserves content negotiation for
`/`, `/privacy` and `/support`. The site runs without client JavaScript.
The screenshot and icon renditions in `public/assets/` preserve the
production variants and URLs.

Browsers and shared caches can reuse the HTML at `/` for 60 seconds before revalidating.
The Markdown response varies by `Accept` and keeps its own cache policy.
The download links point to GitHub’s latest release.

Pushes to `main` deploy the `site` directory through Darkroom’s `programa-site`
Vercel project. Vercel runs `bun run build` and serves the Build Output API
artifact from `.vercel/output` at `https://programa.sh`.

The production environment sets `PUBLIC_SITE_URL` to that origin and
`PUBLIC_SITE_INDEXABLE` to `true`. These values set the canonical URLs and
enable indexing. Preview builds omit the sitemap and ask crawlers to stay out.
