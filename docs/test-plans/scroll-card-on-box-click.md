# Test plan: scroll field card into view on box click (t_41b1b249, story t_f989f56e)

Risk: low (confirmed; touches only `inference-review-page.tsx` and its test). Reviewer: team-lead.
Builder: full-stack-developer (t_7616989b). Out of scope: dimming, zoom, document scroll on card click.

## Approach
vitest + @testing-library/react in `apps/web/components/inference-review-page.test.tsx`
(run: `cd apps/web && npx vitest run components/inference-review-page.test.tsx`).

- jsdom has no `scrollIntoView`. Stub it per test:
  `const scrollSpy = vi.fn(); Element.prototype.scrollIntoView = scrollSpy;` in `beforeEach`; delete/restore in `afterEach`.
  Assert the receiver (`scrollSpy.mock.contexts[0]`) is the card element `[data-field-path="..."]`,
  and the options are `{ block: "center", behavior: "smooth" }`.
- Boxes are SVG `<polygon>`s (no role or label). Select by order, or the builder adds `data-field-path` on the polygon (tell QE).
  In baseJob: page 1 polygon = `/invoiceNumber`; page 2 polygon = `/items/0/description`.
- Cards: `[data-field-path="<path>"]` on each leaf card (per spec approach).
- Collapsed group: set `details.open = false` on the ancestor `<details>` (or click its summary) before the box click.
- Order check: make the stub record `this.closest("details").open` at call time; it must be true.
- Outer page: spy `window.scrollTo`; assert the scroll receiver is inside the list container (`.overflow-y-auto`).
  jsdom cannot prove the page physically did not move, so the manual check backs this up. If the builder scrolls the
  container with `scrollTo`/`scrollTop` instead of `scrollIntoView`, adapt the stub but keep the assertions
  (container scrolled, window not).

## Fixtures
Existing `baseJob` already has: page 1 (angle 0), page 2 (angle 15, rotated), nested `/vendor/name`,
`/items/0/description` (page 2, box), `/items/0/quantity`, `/invoiceNumber` (page 1, box). Reuse it.
Variants via `renderPage({ ...baseJob, fields: [...] })`:
- **noBox**: a leaf with no `boundingBox` (`/vendor/name`; confirm in fixture). Card present, no polygon.
- **deepNested**: `/a/b/c/leaf`, three group levels, leaf has a box on page 1, all `<details>` closed.
- **manyFields**: 30 or more leaves with boxes so the list overflows.

## Cases
| # | Case | Steps | Expected |
|---|------|-------|----------|
| 1 | Box click scrolls list to card | Render baseJob; click polygon for `/invoiceNumber` | `scrollIntoView` called once on that card, block center, smooth; card shows focused styling |
| 2 | Box on another page | Next page; click polygon for `/items/0/description` | scroll called on that card; still "Page 2 of 2" |
| 3 | Collapsed group opens then scrolls | Close `/items` and `/items/0` details; click `/items/0/description` polygon | ancestor details `open === true` when scrollIntoView is called; called once on the card |
| 4 | Nested groups | deepNested: close all 3 ancestors; click box | all ancestors open (not only the nearest), then one scroll. Unrelated closed groups stay closed |
| 5 | Card click does NOT scroll | Click card `/items/0/description` (pattern of existing test ~line 338) | `scrollIntoView` not called; "Page 2 of 2"; card and box highlighted (unchanged) |
| 6 | Card click then box click | Click a card, then a box of another field | exactly one scroll call (from the box), on the box's card |
| 7 | Outer page does not scroll | Box click with `window.scrollTo` spied | `window.scrollTo` not called; receiver is inside the list container; any `focus()` uses `preventScroll: true` |
| 8 | Field with no box is a no-op | noBox: no polygon for it; also box click for a path with no matching card | no scroll, no throw, no console error |
| 9 | Card already visible | Stub `getBoundingClientRect` so the card is inside the container | builder states choice (always centre per spec, or skip when visible); test asserts that choice; page never moves |
| 10 | Repeat click, same box | Click the same polygon twice | scrolls both times (re-centres after the user scrolled away). Effect must not depend only on `focusedPath` changing |
| 11 | Existing suite | Whole file | all existing tests pass; no new act() warnings |
| 12 | No scroll on non-click changes | Type in an input, Approve, Reset | `scrollSpy` not called |

Minimum for the story AC (box scroll, collapsed group, unchanged card click): cases 1, 3, 5. This plan also requires 4, 7, 8, 10, 12.
Case 9 follows the builder's decision; 2, 6, 11 are recommended.

## Automated gates
`cd apps/web && npx vitest run components/inference-review-page.test.tsx`, plus `npx tsc --noEmit` and the repo lint, all green.
Mutation sanity: remove the scroll call and cases 1 and 3 must fail; make card click scroll and case 5 must fail.

## Manual check (multi-group job, rotated page)
Needs a completed job with many fields in several groups and at least 2 pages
(`samples/invoice`, `samples/group-benefits` or `samples/drug-prior-authorization`, uploaded per README/DEMO.md).
No rotated-page sample exists in `samples/` (only the unit fixture has `angle: 15`). If one cannot be produced,
record "rotated page: unit fixture only" and do not block on it.
1. Start the app (README/DEMO.md), open Review for the job. Use a short window or 150% zoom so both the field list and the page can scroll.
2. Scroll the page to a known offset (note `window.scrollY`). Scroll the field list to the top.
3. Click a box whose card is far down the list. Expect: only the list scrolls smoothly, card centred and highlighted, `window.scrollY` unchanged.
4. Collapse the group holding a field (click its summary), click that field's box. Expect: group opens, then the card is centred.
5. Collapse an outer group and its inner group (e.g. line items), click an inner field's box. Expect: both open, card centred.
6. With the list scrolled partway, click a field card. Expect: list does not move; page switches if needed; box highlighted.
7. Click a field that has no box. Expect: nothing scrolls, no console error (DevTools).
8. Click the box of a card already on screen. Expect: no jarring jump, card stays visible and highlighted.
9. Rotated page (if available): switch to it, click boxes, same result as step 3.
10. Keyboard: Tab to a card, Enter/Space still selects; the page does not scroll.
Record pass/fail per step on the build card. QE re-runs steps 3 to 7 at rc-gate.

## Builder confirmation requested
Reply on this card or t_7616989b: (a) plan is clear, (b) your choice for cases 9 and 10, (c) whether polygons get `data-field-path`.
