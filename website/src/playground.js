import { basicSetup, EditorView } from "codemirror";
import {
    StreamLanguage,
    syntaxHighlighting,
    HighlightStyle,
} from "@codemirror/language";
import { tags } from "@lezer/highlight";
import { examples } from "./examples";

const get = (id) => document.getElementById(id);
const selector = get("example");
const message = get("status");
const drafts = [...examples];
const originals = [...examples];
const mode = StreamLanguage.define({
    token(stream) {
        if (stream.eatSpace()) return null;
        if (stream.match(/^\/\/.*/)) return "comment";
        if (stream.match(/^f?"(?:[^"\\]|\\.)*"?/)) return "string";
        if (stream.match(/^\d+\w*/)) return "number";
        if (
            stream.match(
                /^(?:fn|pub|type|if|else|return|import|var|let|mut|read|take|match|throw|throws|try|enum|for|while)\b/,
            )
        )
            return "keyword";
        if (stream.match(/^(?:[A-Z]\w*|[iuf]\d+|bool|usize)\b/))
            return "typeName";
        if (stream.match(/^\w+(?=\()/)) return "function(variableName)";
        if (!stream.match(/^\w+/)) stream.next();
        return null;
    },
});
const colors = HighlightStyle.define([
    { tag: tags.keyword, color: "var(--purple)" },
    { tag: [tags.typeName, tags.string], color: "var(--green)" },
    { tag: tags.function(tags.variableName), color: "var(--blue)" },
    { tag: tags.number, color: "var(--red)" },
    { tag: tags.comment, color: "var(--soft)" },
]);

// Shared text is data only. Never evaluate a URL fragment.
const shared = new URLSearchParams(location.hash.slice(1)).get("code");
if (shared !== null) {
    selector.add(new Option("Shared code"));
    selector.selectedIndex = drafts.length;
    originals.push(shared);
    drafts.push(shared);
}
const editor = new EditorView({
    parent: get("editor"),
    doc: drafts[selector.selectedIndex],
    extensions: [
        basicSetup,
        mode,
        syntaxHighlighting(colors),
        EditorView.lineWrapping,
        EditorView.contentAttributes.of({ "aria-label": "nylon source" }),
        EditorView.updateListener.of((update) => {
            if (!update.docChanged) return;
            drafts[selector.selectedIndex] = update.state.doc.toString();
            render("Edited. Run the example again.");
            message.textContent = "";
        }),
    ],
});
function render(text, error = false) {
    get("output").textContent = text;
    get("output").classList.toggle("error", error);
    get("fix").hidden = !error;
}
function simulate() {
    const code = editor.state.doc.toString();
    const shape = (text) => text.replace(/\b\d+\b/g, "#");
    const index = examples.findIndex((sample) => shape(sample) === shape(code));
    const numbers = code.match(/\b\d+\b/g)?.map(Number) ?? [];
    if (
        index < 0 ||
        numbers.length !== (index === 0 ? 2 : 1) ||
        numbers.some((n) => n > 2147483647) ||
        numbers[0] + numbers[1] > 2147483647
    ) {
        render(
            "This edit needs the nylon compiler.\nDownload main.ny and run:\n\nnylon run main.ny",
        );
        return;
    }
    if (index === 2)
        render(
            "main.ny:8\nerror: use of ticket after move\n\nThe seat now belongs to guest.",
            true,
        );
    else
        render(
            index === 0
                ? "Total: " + (numbers[0] + numbers[1])
                : "Seat: " + numbers[0],
        );
}
function replace(text) {
    editor.dispatch({
        changes: { from: 0, to: editor.state.doc.length, insert: text },
    });
    simulate();
}
selector.onchange = () => replace(drafts[selector.selectedIndex]);
get("reset").onclick = () => replace(originals[selector.selectedIndex]);
get("fix").onclick = () =>
    replace(editor.state.doc.toString().replace("ticket.seat", "guest.seat"));
get("run").onclick = simulate;
document.addEventListener(
    "keydown",
    (event) => {
        if (event.key === "Enter" && (event.ctrlKey || event.metaKey)) {
            event.preventDefault();
            simulate();
        }
    },
    true,
);
async function copy(share) {
    const source = editor.state.doc.toString();
    const url = new URL(location.href);
    url.hash = new URLSearchParams({ code: source }).toString();
    if (share && url.href.length > 16000) {
        message.textContent =
            "This link is too long. Download the file to share it.";
        return;
    }
    const value = share ? url.href : source;
    try {
        await navigator.clipboard.writeText(value);
        message.textContent = share
            ? "Link copied. Anyone with the link can read this code."
            : "Code copied.";
    } catch {
        message.textContent = share
            ? value
            : "Clipboard unavailable. Select the code and copy it manually.";
    }
}
get("copy").onclick = () => copy(false);
get("share").onclick = () => copy(true);
get("download").onclick = () => {
    const link = document.createElement("a");
    link.href = URL.createObjectURL(
        new Blob([editor.state.doc.toString()], { type: "text/plain" }),
    );
    link.download = "main.ny";
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
};
document.body.classList.toggle(
    "dark",
    matchMedia("(prefers-color-scheme: dark)").matches,
);
get("theme").onclick = () => document.body.classList.toggle("dark");
simulate();
