# Admin plan catalog

An administrator can publish a plan and control how subscribers see the
catalog from the hosted Plans page.

## Administrator workflow

1. Open Plans and use New plan or Edit. The existing editor owns the stable
   plan key, name, monthly price, included lines, support and Offered state
   (AD-18). Feature lines come from the Plan features cards in admin
   Settings. Link to Settings from Plans so the administrator can edit
   those features.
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
   their next successful catalog refresh. Both place cards in a single
   horizontal row so every offered plan is visible without scrolling at default
   window or sheet size, and scroll horizontally only when space requires
   without vertical wrapping. Existing subscribers retain their plan and price
   mappings when it retires.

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

## Ordering, billing and layout details

The admin table, preview and catalog endpoint use position then stable key.
Under the existing transaction lock shared by admin writes, a move reads the
current order, checks the requested neighbor and exchanges the two rows.
Keep the numeric slots when all positions are distinct. If a tie prevents
using those slots, assign consecutive positions starting at one in the new
order. Update timestamps and record one AD-17 plan_position entry per changed
row, with actor and no target or values, in the same transaction. Write only
ordering fields. A stale Edit form submitted with its original position leaves
the current position alone. A deliberate numeric edit from a stale position
requires reopening the editor. A successful or stale move redirects (303)
with a notice or alert. An unknown target returns 404 and malformed input 400.

Use saved values and the shared feature-line resolver for the preview. Price
formatting may follow the reader's locale, but the amount and currency agree.
The last offered plan cannot retire. Clearing or replacing a Price preserves
its former mapping for renewals. A current retired plan is named on the
subscription page. Change plan lists offered alternatives. Checkout and Change
plan validate the offered key on the server if a cached card was retired.
The Mac refreshes on page open, foregrounding and its existing periodic read.

Test the fourth plan with a stubbed active, licensed monthly Stripe Price.
Test a 360-point chooser and the change sheet with more cards than fit in one
viewport width. Aim for at least 180 points per card when space permits, with
every plan in one horizontal row and no vertical scroll. Keep the sheet
dismissal action reachable while the cards scroll.
