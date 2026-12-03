// From the repository root: npm exec --yes --package=markdown-it@15.0.3 -- node docs/beta-setup/render.cjs
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const progress = JSON.parse(fs.readFileSync(path.join(__dirname, "progress.json"), "utf8"));
const verified = new Set(progress.verified);
const source = fs.readFileSync(path.join(__dirname, "PRD.md"), "utf8");
const viewPath = path.join(__dirname, "index.html");
const template = fs.readFileSync(viewPath, "utf8");
const rendered = execFileSync("markdown-it", [], { input: source, encoding: "utf8" });
const links = [];

function escapeText(text) {
    return String(text ?? "").replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
}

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
    const status = '<p class="status">' + escapeText(progress.status[key]) + '</p>';
    return '<section class="task" aria-labelledby="' + id + '">' + cards.replace('</h2>', '</h2>' + status) + '</section>';
}).join("\n");

const main = '<main><nav aria-label="Requirements">' + links.join("\n") + "</nav><article>"
    + article + "</article></main>";
const timestamp = new Date(progress.updated).toLocaleString("en-US", {
    timeZone: "America/Phoenix", month: "short", day: "numeric", hour: "numeric", minute: "2-digit"
});
const header = template.replace(/(<header><b>Leverage<\/b>)(?:<time[^>]*>[^<]*<\/time>)?/,
    (_, brand) => brand + '<time datetime="' + progress.updated + '">Updated ' + timestamp + ' · Arizona</time>');
fs.writeFileSync(viewPath, header.replace(/<main>[\s\S]*?<\/main>/, () => main));
