const dialogOpeners = new WeakMap();

document.querySelectorAll("a[data-dialog]").forEach((link) => {
  const dialog = document.getElementById(link.dataset.dialog);
  if (typeof dialog?.showModal !== "function") return;

  link.setAttribute("aria-haspopup", "dialog");

  link.addEventListener("click", (event) => {
    if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;

    dialog.showModal();
    dialogOpeners.set(dialog, link);
    event.preventDefault();
  });

  dialog.querySelector("[data-dialog-cancel]").addEventListener("click", () => dialog.close());
  dialog.addEventListener("close", () => dialogOpeners.get(dialog)?.focus());
});

document.querySelectorAll("form[data-confirm-email]").forEach((form) => {
  const field = form.elements.typed_email;
  const button = form.querySelector("[data-confirm-submit]");
  const error = form.querySelector("[data-email-error]");

  function update() {
    const matches = field.value === form.dataset.confirmEmail;
    const invalid = field.value !== "" && !matches;
    button.disabled = !matches;
    error.hidden = !invalid;
    field.setAttribute("aria-invalid", String(invalid));
  }

  field.addEventListener("input", update);
  window.addEventListener("pageshow", update);
  update();
});

document.querySelectorAll("[data-copy-email]").forEach((button) => {
  const email = button.parentElement.querySelector("[data-email]");
  const status = button.parentElement.querySelector("[data-copy-status]");
  button.hidden = false;

  function selectEmail() {
    email.focus();
    email.select();
    status.textContent = "Email selected. Use your browser’s copy command.";
  }

  button.addEventListener("click", async () => {
    try {
      if (!navigator.clipboard) {
        selectEmail();
        return;
      }

      await navigator.clipboard.writeText(email.value);
      status.textContent = "Email copied.";
    } catch {
      selectEmail();
    }
  });
});

document.querySelectorAll("form[data-changing-plan]").forEach((form) => {
  const button = form.querySelector('button[type="submit"]');
  const label = button.textContent;

  form.addEventListener("submit", () => {
    button.textContent = "Changing plan…";
    button.disabled = true;
    form.setAttribute("aria-busy", "true");
  });

  window.addEventListener("pageshow", () => {
    button.textContent = label;
    button.disabled = false;
    form.removeAttribute("aria-busy");
  });
});

document.querySelectorAll("[data-plan-navigation]").forEach((navigation) => {
  const rail = document.getElementById("plan-cards");
  const previous = navigation.querySelector("[data-plan-previous]");
  const next = navigation.querySelector("[data-plan-next]");
  const cards = Array.from(rail?.querySelectorAll(".plan-feature-card") ?? []);
  if (cards.length < 2 || !previous || !next) return;

  // scrollLeft can have a fractional value, while scrollWidth is rounded.
  const tolerance = 1;
  const end = () => Math.max(0, rail.scrollWidth - rail.clientWidth);

  function updateNavigation() {
    const limit = end();
    navigation.hidden = limit <= tolerance;
    previous.setAttribute("aria-disabled", String(rail.scrollLeft <= tolerance));
    next.setAttribute("aria-disabled", String(rail.scrollLeft >= limit - tolerance));
  }

  function moveToCard(forward) {
    const button = forward ? next : previous;
    if (button.getAttribute("aria-disabled") === "true") return;

    const limit = end();
    const firstEdge = cards[0].getBoundingClientRect().left;
    const stops = cards.map((card) => Math.min(limit, card.getBoundingClientRect().left - firstEdge));
    const position = rail.scrollLeft;
    const target = forward
      ? stops.find((stop) => stop > position + tolerance) ?? limit
      : stops.findLast((stop) => stop < position - tolerance) ?? 0;
    rail.scrollTo({ left: target });
  }

  previous.addEventListener("click", () => moveToCard(false));
  next.addEventListener("click", () => moveToCard(true));
  rail.addEventListener("scroll", updateNavigation, { passive: true });
  window.addEventListener("pageshow", updateNavigation);
  const layout = new ResizeObserver(updateNavigation);
  layout.observe(rail);
  cards.forEach((card) => layout.observe(card));
  updateNavigation();
});

function changedSetting(row) {
  const original = row.querySelector("[data-original-setting]");
  const enabled = row.querySelector('[type="checkbox"]').checked;
  const limit = row.querySelector('[type="number"]')?.value || "";
  return original.value !== (enabled ? "1:" : "0:") + limit;
}

document.querySelectorAll(".plan-feature-card").forEach((card) => {
  function markEdits() {
    const edited = Array.from(card.querySelectorAll("li")).some(changedSetting);
    card.toggleAttribute("data-edited", edited);
    card.querySelector("[data-edit-marker]").hidden = !edited;
  }
  card.addEventListener("input", markEdits);
  markEdits();
});

document.querySelector(".plan-features-form")?.addEventListener("formdata", (event) => {
  for (const row of event.currentTarget.querySelectorAll(".plan-feature-card li")) {
    if (!changedSetting(row)) {
      for (const field of row.querySelectorAll("input")) event.formData.delete(field.name);
    }
  }
  // Preserve the root parameter even when the form contains zero edits.
  event.formData.set("features[_submitted]", "1");
});
const invalidSetting = document.querySelector(".plan-feature-card [aria-invalid=true]");
if (invalidSetting) invalidSetting.focus();

// Apps on a users list row opens the account's apps under the row (AD-6),
// fetched as the profile's apps section. Without JavaScript the link opens
// the profile's apps.
document.querySelectorAll("a[data-apps-url]").forEach((link) => {
  const row = link.closest("tr");
  let appsRow = null;

  link.addEventListener("click", async (event) => {
    if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();

    if (appsRow) {
      appsRow.hidden = !appsRow.hidden;
      link.setAttribute("aria-expanded", String(!appsRow.hidden));
      return;
    }

    appsRow = document.createElement("tr");
    appsRow.className = "apps-row";
    appsRow.setAttribute("role", "row");
    const cell = appsRow.insertCell();
    cell.setAttribute("role", "cell");
    cell.colSpan = row.cells.length;
    cell.setAttribute("aria-busy", "true");
    row.after(appsRow);
    link.setAttribute("aria-expanded", "true");

    try {
      const response = await fetch(link.dataset.appsUrl, { credentials: "same-origin", headers: { Accept: "text/html" } });
      if (!response.ok || response.redirected) throw new Error(String(response.status));
      cell.innerHTML = await response.text();
    } catch {
      const status = document.createElement("p");
      status.setAttribute("role", "status");
      status.textContent = "The apps couldn’t be read. Reload to try again.";
      cell.replaceChildren(status);
    } finally {
      cell.removeAttribute("aria-busy");
    }
  });
});
