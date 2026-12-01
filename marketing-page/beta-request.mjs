const intake = "https://bmolmavzl3z7cqmvhawxc5zdzy0rkzyb.lambda-url.us-east-1.on.aws/intake";
const form = document.querySelector("[data-beta-request]");

if (form && globalThis.crypto?.randomUUID) {
  const button = form.querySelector("button[type=submit]");
  const status = form.querySelector("[data-beta-request-status]");
  let eventId;
  form.hidden = false;

  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    eventId ??= crypto.randomUUID();
    const fields = new FormData(form);
    button.disabled = true;
    status.textContent = "Sending your request…";
    try {
      const response = await fetch(intake, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          site: "leverage",
          event: "waitlist",
          event_id: eventId,
          email: fields.get("email").trim(),
          message: fields.get("message").trim(),
          website: fields.get("website"),
        }),
        signal: AbortSignal.timeout(16_000),
      });
      if (!response.ok || (await response.json()).sent !== true) throw new Error("Request not sent");
      form.reset();
      eventId = undefined;
      status.textContent = "Your request was sent.";
    } catch {
      status.textContent = "Your request could not be sent. Please try again.";
    } finally {
      button.disabled = false;
    }
  });
}
