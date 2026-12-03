# Admin plan catalog

An administrator can publish a plan and control how subscribers see the
catalog from the hosted Plans page.

## Administrator workflow

1. Open Plans and use New plan or Edit. The existing editor owns the stable
   plan key, name, monthly price, included lines, support and Offered state
   (AD-18). Feature lines come from the plan features grid in admin Settings.
   Link to that grid from Plans so the administrator can edit those lines.
2. Move a row one place up or down from the list. The full list includes
   retired plans. Each control names its plan for assistive technology,
   works from the keyboard with JavaScript off and is unavailable at the
   corresponding end. A move exchanges the selected row with the neighbor
   shown, even when numeric positions are tied. All other rows retain their
   relative order. Keep the existing numeric editor for direct placement.
3. Expand an app preview on Plans to see the saved, offered cards in order.
   Each card shows its name, monthly price, resolved feature lines, custom
   included lines and support, in the same sequence as the Mac chooser.
   Saving and returning to Plans updates the preview. It has no billing
   actions and contains no retired cards.
4. The native Choose plan and Change plan views read this same order on
   their next successful catalog refresh. Both wrap cards to the available
   width and permit scrolling for additional rows and long card text.
   Existing subscribers retain their plan and price mappings when it retires.

## Acceptance

- Add a fourth plan, edit its name and included lines, and move it past a
  neighbor. Refresh the admin list and app catalog. The saved card content
  and offered order agree. Retire the plan and confirm it leaves both
  choosers while its key and subscriber details remain available.
- Exercise up, down, ties, boundaries and a repeated or stale submission.
  If the specified neighbor is no longer adjacent on that side, report
  that the list changed and show its current order. Apply no partial move.
- Use the existing admin browser authorization, CSRF and audit transaction.
  Record each changed position. Moving plans makes no Stripe request and
  changes only positions. Reject invalid directions and malformed requests.
- Check the preview with retired plans, ordered feature and custom lines,
  support copy and HTML-sensitive text. Check the native views with one,
  three and more than three offered plans and at a narrow window width.
