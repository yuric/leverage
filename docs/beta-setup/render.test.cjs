const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { test } = require("node:test");

function checklistCopy(t) {
    const folder = fs.mkdtempSync(path.join(os.tmpdir(), "beta-checklist-"));
    t.after(() => fs.rmSync(folder, { recursive: true }));
    for (const name of ["PRD.md", "index.html", "progress.json", "render.cjs"]) {
        fs.copyFileSync(path.join(__dirname, name), path.join(folder, name));
    }

    return folder;
}

test("in-progress items have a visible label and keep their boxes unchecked", t => {
    const folder = checklistCopy(t);
    const file = path.join(folder, "progress.json");
    const progress = JSON.parse(fs.readFileSync(file, "utf8"));
    progress.inProgress = ["1", "1.1", "1.2", "1.3"];
    progress.verified = ["2", "2.1"];
    fs.writeFileSync(file, JSON.stringify(progress));
    execFileSync(process.execPath, [path.join(folder, "render.cjs")]);
    const page = fs.readFileSync(path.join(folder, "index.html"), "utf8");
    const boxes = [...page.matchAll(/<input type="checkbox" disabled data-item="([\d.]+)"[^>]*>/g)];
    assert.equal(boxes.length, 28);
    assert.deepEqual(boxes.filter(([box]) => box.endsWith(" checked>")).map(([, id]) => id), progress.verified);
    assert.deepEqual(
        [...page.matchAll(/<span class="in-progress" id="progress-([\d.]+)">In progress<\/span>/g)].map(([, id]) => id),
        progress.inProgress
    );
    for (const [box, id] of boxes.filter(([, id]) => progress.inProgress.includes(id))) {
        assert.ok(box.includes('aria-describedby="progress-' + id + '"'));
    }
});

test("an item cannot be both in progress and verified", t => {
    const folder = checklistCopy(t);
    const file = path.join(folder, "progress.json");
    const progress = JSON.parse(fs.readFileSync(file, "utf8"));
    progress.inProgress = ["1.1"];
    progress.verified = ["1.1"];
    fs.writeFileSync(file, JSON.stringify(progress));
    assert.throws(
        () => execFileSync(process.execPath, [path.join(folder, "render.cjs")], { stdio: "pipe" }),
        /Invalid checklist IDs/
    );
});

test("delivery results render under their task, checked only when done", t => {
    const folder = checklistCopy(t);
    const file = path.join(folder, "progress.json");
    const progress = JSON.parse(fs.readFileSync(file, "utf8"));
    progress.results = { "3": [
        { done: true, label: "Done <one>" }, { done: false, label: "Open & two" },
        { done: true, waived: true, label: "Owner said no" }
    ] };
    fs.writeFileSync(file, JSON.stringify(progress));
    execFileSync(process.execPath, [path.join(folder, "render.cjs")]);
    const page = fs.readFileSync(path.join(folder, "index.html"), "utf8");
    const lists = [...page.matchAll(/<ul class="delivery-results">([\s\S]*?)<\/ul>/g)];
    assert.equal(lists.length, 1);
    const section = page.match(/<section class="task" aria-labelledby="make-provider-install[^"]*">[\s\S]*?<\/section>/)[0];
    assert.ok(section.includes(lists[0][0]));
    assert.deepEqual(
        [...lists[0][1].matchAll(/<input type="checkbox" disabled( checked)?> ([^<]*)</g)].map(([, checked, label]) => [!!checked, label]),
        [[true, "Done &lt;one&gt;"], [false, "Open &amp; two"]]
    );
    assert.ok(lists[0][1].includes('<li class="waived"><span class="waived-mark">Waived</span> Owner said no</li>'));
});
