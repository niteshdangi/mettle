import { defineConfig } from "astro/config";
import starlight from "@astrojs/starlight";
import { prepareDocs, book, grammar } from "./docs.mjs";
prepareDocs();
export default defineConfig({
    site: "https://nylon-lang.org",
    integrations: [
        starlight({
            title: "nylon",
            logo: { src: "./public/mark.svg" },
            favicon: "/mark.svg",
            customCss: ["./src/docs.css"],
            expressiveCode: { shiki: { langs: [grammar] } },
            sidebar: [
                { label: "Documentation", link: "/docs/" },
                { label: "The book", link: "/docs/book/" },
                ...book(),
                ...Object.entries({
                    reference: "Language reference",
                    api: "Standard library",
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
