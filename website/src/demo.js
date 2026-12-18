const examples = [
    `import std.io

type Cart { total: i32 }

fn add(mut cart: Cart, price: i32) {
    cart.total += price
}

fn main() {
    var cart = Cart(total: 12)
    add(mut cart, 8)
    io.print(f"Total: {cart.total}\\n")
}`,
    ...[false, true].map(
        (bad) => `import std.io

type Ticket { seat: i32 }

fn main() {
    let ticket = Ticket(seat: 24)
    let guest = take ticket
    io.print(f"Seat: {${bad ? "ticket" : "guest"}.seat}\\n")
}`,
    ),
];
let current = 0;
function show(n) {
    repair.hidden = n !== 2;
    current = n;
    document
        .querySelectorAll(".bar button")
        .forEach((b, i) => i < 3 && selectButton(b, n === i));
    src.innerHTML = examples[n]
        .split("\n")
        .map(
            (l, i) =>
                "<div><small>" +
                (i + 1) +
                "</small>" +
                l.replace(
                    /f".*"|\b(import|let|type|fn|var|mut|take|i32|Cart|Ticket|add|print|main|\d+)\b/g,
                    (x) => {
                        let tag = x.includes('"')
                            ? "s"
                            : /^\d/.test(x)
                              ? "em"
                              : /^(Cart|Ticket|i32)$/.test(x)
                                ? "u"
                                : /^(add|print|main)$/.test(x)
                                  ? "i"
                                  : "b";
                        return "<" + tag + ">" + x + "</" + tag + ">";
                    },
                ) +
                "</div>",
        )
        .join("");
    src.querySelectorAll("em").forEach((node, i) => {
        const field = document.createElement("input");
        field.value = node.textContent;
        field.inputMode = "numeric";
        field.maxLength = 3;
        field.setAttribute(
            "aria-label",
            n ? "Seat number" : i ? "Price" : "Starting total",
        );
        field.oninput = () => {
            field.style.width = Math.max(2, field.value.length + 0.5) + "ch";
            result.textContent = "Press Run";
            result.className = "";
            kind.textContent = "Preview";
        };
        field.onkeydown = (e) => {
            if (e.key === "Enter") runSample();
        };
        node.replaceChildren(field);
    });
    runSample();
}
function fixTicket() {
    const seat = values()[0];
    show(1);
    const input = src.querySelector("input");
    input.value = seat;
    input.dispatchEvent(new Event("input"));
    runSample();
    own.focus();
}
function values() {
    return Array.from(src.querySelectorAll("input"), (el) => el.value);
}
function runSample() {
    const v = values();
    const bad = v.some((x) => !/^\d{1,3}$/.test(x));
    kind.textContent = bad ? "Input" : current === 2 ? "Line 8" : "Output";
    result.className = bad || current === 2 ? "err" : "";
    result.textContent = bad
        ? "Enter a number from 0 to 999."
        : current === 2
          ? "error: use of ticket after move"
          : current
            ? "Seat: " + Number(v[0])
            : "Total: " + (Number(v[0]) + Number(v[1]));
}
function edited() {
    let i = 0;
    return examples[current].replace(/\b\d+\b/g, () => values()[i++]);
}
async function copyCode(el) {
    try {
        await navigator.clipboard.writeText(edited());
        el.textContent = "Copied";
    } catch {
        getSelection().selectAllChildren(src);
        el.textContent = "Selected";
    }
    setTimeout(() => (el.textContent = "Copy"), 1500);
}
function chart() {
    protocol.href =
        "data:text/plain;charset=utf-8," +
        encodeURIComponent(
            "Workload: " +
                job.selectedOptions[0].textContent +
                "\nRecord machine, OS, compiler versions, flags, source revisions and input checksum. Verify outputs match. Clear build cache before each clean build. Change the same function for each incremental run. Time execution separately. Publish all 30 timings per case and medians with the runner and input generator.",
        );
    let rows = ["simulated,workload,language,runtime_ms,clean_s,rebuild_ms"];
    let n = +job.value;
    description.textContent =
        (n
            ? "Sort one million 32-bit integers."
            : "Parse a 100 MB JSON file.") +
        " Compare runtime, clean builds, and rebuilds.";
    plots.innerHTML = ["Runtime", "Clean build", "Incremental build"]
        .map((t, i) => {
            let v = (
                n
                    ? [
                          [44, 48, 42, 43, 41],
                          [1.8, 3.2, 1.5, 2.1, 2.4],
                          [112, 142, 94, 122, 171],
                      ]
                    : [
                          [82, 78, 94, 83, 76],
                          [2.8, 4.6, 3.2, 2.7, 3.4],
                          [136, 218, 152, 162, 189],
                      ]
            )[i];
            return (
                '<div class="plot"><h2>' +
                t +
                "</h2><p>" +
                [
                    "Execute the compiled program",
                    "Build with an empty cache",
                    "Rebuild after a one-line edit",
                ][i] +
                "</p>" +
                v
                    .map(
                        (x, j) =>
                            '<div class="metric">' +
                            ["nylon", "Rust", "Go", "Zig", "C++"][j] +
                            '<div class="rail"><div style="width:' +
                            (100 * x) / Math.max(...v) +
                            '%"></div></div><span>' +
                            x +
                            (i === 1 ? " s" : " ms") +
                            "</span></div>",
                    )
                    .join("") +
                "</div>"
            );
        })
        .join("");
    ["nylon", "Rust", "Go", "Zig", "C++"].forEach((l, j) =>
        rows.push(
            [
                "true",
                job.selectedOptions[0].textContent,
                l,
                ...Array.from(document.querySelectorAll(".plot"), (a) =>
                    parseFloat(
                        a.querySelectorAll(".metric span")[j].textContent,
                    ),
                ),
            ].join(","),
        ),
    );
    csv.href =
        "data:text/csv;charset=utf-8," + encodeURIComponent(rows.join("\n"));
}
const tabButtons = [...document.querySelectorAll("#tabs button")];
function tab(i) {
    tabButtons.forEach((b, j) => selectButton(b, i === j));
    shell.innerHTML =
        [
            '<s>sha256sum</s> "ARCHIVE"',
            '<s>shasum</s> -a 256 "ARCHIVE"',
            '<s>Get-FileHash</s> "ARCHIVE" -Algorithm SHA256',
        ][i] +
        "\n\n" +
        (i === 2
            ? '# PowerShell · unpacked in $HOME\\nylon\n<b>$env:Path</b> = "$HOME\\nylon\\bin;$env:Path"'
            : "# " +
              (i ? "zsh" : "Bash") +
              ' · unpacked in $HOME/nylon\n<b>export</b> PATH="$HOME/nylon/bin:$PATH"') +
        "\n\n<s>nylon</s> --version";
}
tabButtons.forEach((b, i) => (b.onclick = () => tab(i)));
function selectButton(button, on) {
    button.classList.toggle("active", on);
    button.setAttribute("aria-pressed", String(on));
}
const systemTheme = matchMedia("(prefers-color-scheme: dark)");
let customTheme = false;
function applyTheme(dark) {
    document.body.classList.toggle("dark", dark);
    theme.setAttribute(
        "aria-label",
        dark ? "Switch to light theme" : "Switch to dark theme",
    );
}
applyTheme(systemTheme.matches);
systemTheme.onchange = () => {
    if (!customTheme) applyTheme(systemTheme.matches);
};
theme.onclick = () => {
    customTheme = true;
    applyTheme(!document.body.classList.contains("dark"));
};
function toggleMenu(open) {
    links.classList.toggle("open", open);
    menu.setAttribute("aria-expanded", String(open));
}
menu.onclick = () => toggleMenu(!links.classList.contains("open"));
links.onclick = () => toggleMenu(false);
document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && links.classList.contains("open")) {
        toggleMenu(false);
        menu.focus();
    }
});
const platform = navigator.userAgentData?.platform || navigator.platform || "";
show(0);
tab(/win/i.test(platform) ? 2 : /mac/i.test(platform) ? 1 : 0);
chart();
