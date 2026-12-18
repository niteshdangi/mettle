import {
    readFileSync,
    readdirSync,
    mkdirSync,
    writeFileSync,
    rmSync,
} from "node:fs";
import { resolve, relative, dirname, join } from "node:path";

const repo = resolve(process.env.NYLON_ROOT || "..");
const root = join(repo, "docs");
const output = "src/content/docs/docs";
const read = (file) => readFileSync(join(root, file), "utf8");
const route = (file) =>
    "/docs/" + file.replace(/(?:README)?\.md$/, "").replace(/([^/])$/, "$1/");
const source = "https://github.com/niteshdangi/mettle/blob/main/";

function link(file, href) {
    if (/^(?:[a-z]+:|#|\/)/i.test(href)) return href;
    const [path, anchor] = href.split("#");
    const target = join(dirname(file), path);
    if (file === "api/README.md" && href === "../../library/core/num.ny")
        return "/library/core-num/";
    const url =
        target.endsWith(".md") && !target.startsWith("../")
            ? route(target)
            : source + relative(repo, join(root, target));
    return anchor ? url + "#" + anchor : url;
}

function summary(raw, title) {
    if (title === "nylon documentation")
        return "Install nylon, learn the language, and browse the standard library, toolchain, examples, and diagnostics.";
    if (["core", "alloc", "std"].includes(title))
        return (
            "Browse the module declarations and source files for nylon’s " +
            title +
            " library."
        );
    const intro = raw
        .replace(/^`{3,}[^\n]*\n[\s\S]*?^`{3,}\s*$/gm, "")
        .split(/\n\s*\n/)
        .find((block) => /^(?:[A-Za-z]|`[^`])/.test(block));
    const text = (intro || "")
        .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
        .replace(/[`*]/g, "")
        .replace(/\s+/g, " ")
        .trim();
    if (!text) return title + " in the nylon documentation.";
    if (text.length <= 160) return text;
    return text.slice(0, 157).replace(/\s+\S*$/, "") + "…";
}

export function prepareDocs() {
    const files = readdirSync(root, { recursive: true }).filter((f) =>
        f.endsWith(".md"),
    );
    // Only the generated subtree is replaced. The original Markdown stays in the language checkout.
    rmSync(output, { recursive: true, force: true });
    for (const file of files) {
        const raw = read(file);
        const title = raw.match(/^# (.+)$/m)[1];
        const body = raw
            .replace(/^<img .*\n/, "")
            .replace(/^# .+$/m, "")
            .replace(
                /\]\(([^)\s]+)\)/g,
                (_, href) => "](" + link(file, href) + ")",
            )
            .replaceAll("```ebnf", "```text")
            .replaceAll(
                "```nylon,compile_fail",
                '```nylon title="Compile-time error"',
            );
        const dest = join(output, file.replace(/README\.md$/, "index.md"));
        mkdirSync(dirname(dest), { recursive: true });
        writeFileSync(
            dest,
            "---\ntitle: " +
                JSON.stringify(title) +
                "\ndescription: " +
                JSON.stringify(summary(raw, title)) +
                "\n---\n" +
                body,
        );
    }
}

export function book() {
    const groups = [];
    for (const line of read("book/README.md").split("\n")) {
        if (line.startsWith("## "))
            groups.push({ label: line.slice(3), items: [] });
        const match = line.match(/^\d+\. \[(.+?)\]\((.+?\.md)\)/);
        if (match)
            groups.at(-1).items.push({
                label: match[1],
                link: route("book/" + match[2]),
            });
    }
    return groups.filter((group) => group.items.length);
}
export const grammar = JSON.parse(
    readFileSync(
        join(repo, "editors/vscode/syntaxes/nylon.tmLanguage.json"),
        "utf8",
    ),
);
