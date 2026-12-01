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
