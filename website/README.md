# nylon website

Use Node.js 24.22 or newer. Run these commands in the website directory.

```sh
npm ci
npm run dev
```

Use `npm run build` to generate the static site and Pagefind index in `dist/`. Run `npm run preview` to test search against the built site.

## Content

Edit Markdown in the language repository’s `docs/` directory. The site imports it on startup and on each build. Restart the development server after changing Markdown. The book index supplies chapter order. Syntax highlighting uses the nylon grammar from the VS Code extension.

The language checkout defaults to the parent directory. If the website has its own repository, set `NYLON_ROOT` to the path of a local language checkout, including its docs and editor grammar.

```sh
NYLON_ROOT=../nylon npm run build
```

The homepage examples run a browser simulation. The benchmark charts and CSV use illustrative data. Replace these with compiler execution and measured benchmark data before public deployment.

## Release snapshots

Run `npm run snapshot -- v1.2.3` from the website checkout for that release,
with `NYLON_ROOT` pointing to the matching language checkout. Replace the
example tag with the actual release tag. The command labels the current
inputs and does not switch Git branches. It refuses to overwrite an existing
snapshot.

Keep the resulting `.releases/v1.2.3/` directory as a release artifact.
Restore all published snapshots before running `npm run build` on the latest
checkout. Set `NYLON_ARCHIVES` to a shared artifact directory outside the
build output to use it in place of `.releases/`.

The build indexes the latest pages first, then copies each snapshot and its
own Pagefind index under `/versions/<tag>/`. Use `npm run preview` to test
version selection. The selector stays hidden when no snapshots are present.
Switching preserves the page path and section when available, falling back
to the target documentation index if the page is missing.

## Playground

The editor at `/playground/` keeps edits separately for each example while
the page is open. Share copies a URL containing the source in its fragment.
Anyone with the link can read the code. Avoid sharing secrets.

Run example simulates the bundled programs with edited numeric literals.
For arbitrary code, download `main.ny` and use `nylon run main.ny`.

## Cloudflare Pages

Use `website` as the project root inside the language repository. After
moving the site to its own repository, use the repository root and supply
the language checkout described above. Install dependencies with `npm ci`,
build with `npm run build`, and publish `dist`. The Node version is pinned
in `.node-version`. Use the npm build command so the archive assembly step runs.

For a private review, use a project protected by Cloudflare Access. The
headers and robots directives control indexing and caching, not access.
The canonical origin is `https://nylon-lang.org`. The simulated benchmarks
page is excluded from the sitemap and carries a noindex directive.
