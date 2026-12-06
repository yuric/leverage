// From the repository root: npm exec --yes --package=markdown-it@15.0.3 -- node docs/beta-setup/render.cjs
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");

const progress = JSON.parse(fs.readFileSync(path.join(__dirname, "progress.json"), "utf8"));
const verified = new Set(progress.verified);
const inProgress = new Set(progress.inProgress);
const source = fs.readFileSync(path.join(__dirname, "PRD.md"), "utf8");
const viewPath = path.join(__dirname, "index.html");
const template = fs.readFileSync(viewPath, "utf8");
const rendered = execFileSync("markdown-it", [], { input: source, encoding: "utf8" });
const links = [];
const items = new Set();

function escapeText(text) {
    return String(text ?? "").replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
}

function deliveryResults(key) {
    const results = progress.results?.[key] || [];
    if (results.length === 0) return "";
    const rows = results.map(({ done, waived, label }) => waived
        ? '<li class="waived"><span class="waived-mark">Waived</span> ' + escapeText(label) + '</li>'
        : '<li><label><input type="checkbox" disabled' + (done ? ' checked' : '') + '> '
            + escapeText(label) + '</label></li>');
    return '<h3>Delivery results</h3><ul class="delivery-results">' + rows.join("") + '</ul>';
}

function checkbox(id, label) {
    if (items.has(id)) throw new Error("Duplicate checklist item " + id);
    items.add(id);
    return '<input type="checkbox" disabled data-item="' + id + '" aria-label="' + label
        + '"' + (inProgress.has(id) ? ' aria-describedby="progress-' + id + '"' : '')
        + (verified.has(id) ? ' checked' : '') + '>';
}

function progressLabel(id, inNavigation = false) {
    if (!inProgress.has(id)) return "";
    const attribute = inNavigation ? "" : ' id="progress-' + id + '"';
    return '<span class="in-progress"' + attribute + '>In progress</span>';
}

const article = rendered.split(/(?=<h2>)/).map(section => {
    const heading = section.match(/^<h2>([^<]+)<\/h2>/);
    if (!heading) {
        if (section.startsWith("<h2>")) throw new Error("Unsupported section heading");
        return section;
    }
    const title = heading[1];
    const id = title.replace(/^\d+\. /, "").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/-$/, "");
    const key = title.match(/^(\d+)\. /)?.[1];
    const navStatus = inProgress.has(key) ? ' ' + progressLabel(key, true) : "";
    links.push('<a href="#' + id + '">' + title + navStatus + '</a>');
    const label = title.replaceAll('"', "&quot;");
    const headingText = inProgress.has(key) ? '<span>' + title + ' ' + progressLabel(key) + '</span>' : title;
    const contents = section.replace(heading[0], () => '<h2 id="' + id + '">'
        + (key ? checkbox(key, label) : "") + headingText + '</h2>');
    if (!key) return contents;
    let subtask = 0;
    const cards = contents.replace(/(<h3>Subtasks<\/h3>\s*<ol>)([\s\S]*?)(<\/ol>)/, (_, open, list, close) =>
        open + list.replace(/<li>/g, () => {
            subtask++;
            const subtaskID = key + "." + subtask;
            return "<li>" + checkbox(subtaskID, "Task " + key + ", subtask " + subtask) + progressLabel(subtaskID);
        }) + close);
    if (subtask !== 3 || !progress.status[key]) throw new Error("Incomplete task " + key);
    const status = '<p class="status">' + escapeText(progress.status[key]) + '</p>';
    return '<section class="task" aria-labelledby="' + id + '">' + cards.replace('</h2>', () => '</h2>' + deliveryResults(key) + status) + '</section>';
}).join("\n");

if (items.size !== 28 || verified.size !== progress.verified.length ||
    inProgress.size !== progress.inProgress.length ||
    [...inProgress].some(id => !items.has(id) || verified.has(id)) ||
    [...verified].some(id => !items.has(id))) throw new Error("Invalid checklist IDs");
for (let task = 1; task <= 7; task++) {
    if (!items.has(String(task))) throw new Error("Missing task " + task);
}

const main = '<main><nav aria-label="Requirements">' + links.join("\n") + "</nav><article>"
    + article.replace("</h1>", '</h1><p class="status">A check marks work verified by tests or rehearsal on a reviewed revision that passed CI. A checked task also meets its release acceptance criteria.</p>') + "</article></main>";
const timestamp = new Date(progress.updated).toLocaleString("en-US", {
    timeZone: "America/Phoenix", month: "short", day: "numeric", hour: "numeric", minute: "2-digit"
});
const header = template.replace(/(<header><b>Leverage<\/b>)(?:<time[^>]*>[^<]*<\/time>)?/,
    (_, brand) => brand + '<time datetime="' + progress.updated + '">Updated ' + timestamp + ' · Arizona</time>');
const view = header.replace(/<main>[\s\S]*?<\/main>/, () => main);
if (!view.includes(main)) throw new Error("Missing checklist layout");
if (process.argv.includes("--check")) {
    if (view !== template) throw new Error("Regenerate the beta setup checklist");
} else {
    fs.writeFileSync(viewPath, view);
}
