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
