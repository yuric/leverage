// From the repository root: npm exec --yes --package=markdown-it@15.0.3 -- node docs/beta-setup/render.cjs
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const verified = new Set(["3.1"]);
const source = fs.readFileSync(path.join(__dirname, "PRD.md"), "utf8");
const viewPath = path.join(__dirname, "index.html");
const template = fs.readFileSync(viewPath, "utf8");
const rendered = execFileSync("markdown-it", [], { input: source, encoding: "utf8" });
const links = [];

function checkbox(id, label) {
    return '<input type="checkbox" disabled data-item="' + id + '" aria-label="' + label
        + '"' + (verified.has(id) ? ' checked' : '') + '>';
}

const article = rendered.split(/(?=<h2>)/).map(section => {
    const heading = section.match(/^<h2>([^<]+)<\/h2>/);
    if (!heading) return section;
    const title = heading[1];
    const id = title.replace(/^\d+\. /, "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/-$/, "");
    links.push('<a href="#' + id + '">' + title + '</a>');
    const key = title.match(/^(\d+)\. /)?.[1];
    const label = title.replaceAll('"', "&quot;");
    const contents = section.replace("<h2>", '<h2 id="' + id + '">' + (key ? checkbox(key, label) : ""));
    if (!key) return contents;
    let subtask = 0;
    const cards = contents.replace(/<li>/g, () => {
        subtask++;
        return "<li>" + checkbox(key + "." + subtask, "Task " + key + ", subtask " + subtask);
    });
    return '<section class="task" aria-labelledby="' + id + '">' + cards + '</section>';
}).join("\n");

const main = '<main><nav aria-label="Requirements">' + links.join("\n") + "</nav><article>"
    + article + "</article></main>";
fs.writeFileSync(viewPath, template.replace(/<main>[\s\S]*?<\/main>/, () => main));
