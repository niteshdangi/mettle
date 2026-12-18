import sitemap from "@astrojs/sitemap";
import { defineConfig } from "astro/config";
import starlight from "@astrojs/starlight";
import { prepareDocs, book, grammar } from "./docs.mjs";
prepareDocs();
export default defineConfig({
    base: process.env.NYLON_VERSION
        ? "/versions/" + process.env.NYLON_VERSION
        : "/",
    cacheDir: process.env.NYLON_VERSION
        ? "./node_modules/.astro-" + process.env.NYLON_VERSION
        : "./node_modules/.astro",
    site: "https://nylon-lang.org",
    integrations: [
        sitemap({
            filter: (page) =>
                !/^\/(?:versions\/[^/]+\/)?benchmarks\/$/.test(
                    new URL(page).pathname,
                ),
        }),
        starlight({
            head: [
                {
                    tag: "meta",
                    attrs: {
                        property: "og:image",
                        content: "https://nylon-lang.org/nylon.png",
                    },
                },
            ],
            title: "nylon",
            components: { SiteTitle: "./src/SiteTitle.astro" },
            logo: { src: "./public/mark.svg" },
            favicon: "/mark.svg",
            customCss: ["./src/docs.css"],
            expressiveCode: { shiki: { langs: [grammar] } },
            sidebar: [
                { label: "Documentation", link: "/docs/" },
                {
                    label: "The book",
                    collapsed: true,
                    items: [
                        { label: "Introduction", link: "/docs/book/" },
                        ...book(),
                    ],
                },
                {
                    label: "Standard library",
                    items: [
                        { label: "Module directory", link: "/docs/api/" },
                        { label: "core", link: "/docs/api/core/" },
                        { label: "alloc", link: "/docs/api/alloc/" },
                        { label: "std", link: "/docs/api/std/" },
                        {
                            label: "core.num",
                            items: [
                                {
                                    label: "Integer parsing",
                                    link: "/library/core-num/",
                                },
                                {
                                    label: "parse",
                                    link: "/library/core-num/parse/",
                                },
                                {
                                    label: "parse_radix",
                                    link: "/library/core-num/parse-radix/",
                                },
                            ],
                        },
                    ],
                },
                ...Object.entries({
                    reference: "Language reference",
                    guides: "Practical guides",
                    examples: "Examples",
                    errors: "Diagnostics",
                    contributing: "Contributing",
                    internals: "Internals",
                }).map(([dir, label]) => ({
                    label,
                    collapsed: true,
                    items: [{ autogenerate: { directory: "docs/" + dir } }],
                })),
            ],
        }),
    ],
});
