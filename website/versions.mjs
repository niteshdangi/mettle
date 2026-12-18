import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import {
    cpSync,
    existsSync,
    mkdirSync,
    readdirSync,
    renameSync,
    writeFileSync,
    mkdtempSync,
    rmSync,
} from "node:fs";
import { join, resolve } from "node:path";

const archive = resolve(process.env.NYLON_ARCHIVES || ".releases");
const release = /^v\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$/;

if (process.argv[2] === "snapshot") {
    const tag = process.argv[3];
    if (!release.test(tag))
        throw Error("Expected a release tag such as v1.2.3");
    const target = join(archive, tag);
    if (existsSync(target)) throw Error("Snapshot already exists: " + tag);
    mkdirSync(archive, { recursive: true });
    const temp = mkdtempSync(join(archive, ".building-"));
    try {
        execFileSync("astro", ["build", "--outDir", temp], {
            stdio: "inherit",
            env: { ...process.env, NYLON_VERSION: tag },
        });
        // Astro prefixes navigation and assets, but leaves absolute Markdown and homepage links unchanged.
        for (const name of readdirSync(temp, { recursive: true }).filter(
            (name) => name.endsWith(".html"),
        )) {
            const file = join(temp, name);
            const html = readFileSync(file, "utf8")
                .replaceAll(
                    /href="\/(?=(docs|library|playground|benchmarks)\/)/g,
                    `href="/versions/${tag}/`,
                )
                .replaceAll(
                    "github.com/niteshdangi/mettle/blob/main/",
                    `github.com/niteshdangi/mettle/blob/${tag}/`,
                );
            writeFileSync(file, html);
        }
        renameSync(temp, target);
    } finally {
        rmSync(temp, { recursive: true, force: true });
    }
} else {
    // Assemble after Pagefind has indexed the current site.
    const tags = existsSync(archive)
        ? readdirSync(archive).filter((name) => release.test(name))
        : [];
    tags.sort((a, b) => b.localeCompare(a, "en", { numeric: true }));
    for (const tag of tags) {
        const dir = join(archive, tag);
        for (const file of ["docs/index.html", "pagefind/pagefind.js"]) {
            if (!existsSync(join(dir, file)))
                throw Error("Incomplete snapshot: " + tag);
        }
        cpSync(dir, join("dist/versions", tag), { recursive: true });
    }
    writeFileSync("dist/versions.json", JSON.stringify(tags));
}
