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
const platform = navigator.userAgentData?.platform || navigator.platform || "";
show(0);
tab(/win/i.test(platform) ? 2 : /mac/i.test(platform) ? 1 : 0);
