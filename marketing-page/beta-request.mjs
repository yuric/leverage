const intake = "https://bmolmavzl3z7cqmvhawxc5zdzy0rkzyb.lambda-url.us-east-1.on.aws/intake";
const form = document.querySelector("[data-beta-request]");

if (form && globalThis.crypto?.randomUUID) {
  const button = form.querySelector("button[type=submit]");
  const status = form.querySelector("[data-beta-request-status]");
  let pending;
  const unavailable = document.querySelector("[data-beta-request-unavailable]");
  if (unavailable) unavailable.hidden = true;
  form.hidden = false;

  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    if (button.disabled) return;
    const fields = new FormData(form);
    const details = {
      email: fields.get("email").trim(),
      message: fields.get("message").trim(),
      website: fields.get("website"),
    };
    const payload = JSON.stringify(details);
    if (pending?.payload !== payload) pending = { payload, id: crypto.randomUUID() };
    button.disabled = true;
    status.textContent = "Sending your request…";
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 16_000);
    try {
      const response = await fetch(intake, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        credentials: "omit",
        redirect: "error",
        body: JSON.stringify({
          site: "leverage",
          event: "waitlist",
          event_id: pending.id,
          ...details,
        }),
        signal: controller.signal,
      });
      if (!response.ok) throw new Error("Request not sent");
      const receipt = await response.json();
      const accepted = ["accepted", "duplicate"];
      if (receipt.sent !== true || !accepted.includes(receipt.channels?.sms) || !accepted.includes(receipt.channels?.email)) {
        throw new Error("Request not accepted");
      }
      form.reset();
      pending = undefined;
      status.textContent = "Your request was sent.";
    } catch {
      status.textContent = "Your request could not be sent. Please try again.";
    } finally {
      clearTimeout(timeout);
      button.disabled = false;
    }
  });
}
