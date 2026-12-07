# Far jump in the session timeline

4 December 2026. Measured offscreen on the Mac build host (Debug build, test target, nothing on screen),
on a 30,000-row session of mixed row heights (`longMixedSession(turns: 6_000)`).

## The problem

The timeline is a `LazyVStack` in a `ScrollView`. A `scrollTo(id:)` to a row far from the mounted ones can
lay out every row between them in one pass. On the 30,000-row session, a jump 15,000 rows up landed
139,175 points away from its target, and the send that followed held the main thread 30.7 to 51.6 s in
one layout pass.

## The change

The timeline mounts a bounded window of display items (`TimelineWindow`): the last 120 when a session opens
or returns to latest, at most 240 ever. A jump to an item outside the window replaces the window with 20
items above the target and 60 below, and lands the target 16 points from the top (`TimelineLanding`). No
scroll crosses more items than the window holds. A scroll coming to rest within 20 items of the window's
edge adds 60 items on that side. An older page from the daemon lands above the window, which is keyed by
its first item's id, so nothing mounted moves.

## Measured

Two runs of the far-jump suite at the window step, 33 jumps and 33 returns each:

| Event | Main thread held | Counted scrolls | Row bodies | Items mounted |
|---|---|---|---|---|
| Far jump, 15,000 rows up | 27 to 154 ms, median 57 and 80 ms | 2 to 4 | at most 60 | 81 |
| Return to latest | 40 to 112 ms | 1 or 2 | at most 24 | 120 |
| Appended row while following | (not timed) | 0 | 2 | 121 to 128 compared by `ForEach` |
| Trim while following | (not timed) | 0 | | back to 120 |
| Scroll step of 500 points | (not timed) | 0 | 0 to 6 | unchanged |

An appended row walks 3 to 5 timeline rows to update the display items and draws the session view once.
A scroll step draws no session view and one scroller body. The long-session test that stalled before
now holds the main thread 93 ms on its jump and 68 ms on its send.

## Extension, history window and restore

Two runs of the far-jump suite at the head of the fixes below (Debug, offscreen), 5 December 2026:

| Event | Main thread held | Counted scrolls | Row bodies | Items mounted |
|---|---|---|---|---|
| Far jump, 15,000 rows up (33 per run) | 32 to 142 ms, median 80 ms | 2 to 5 | at most 120 | 81 |
| Return to latest | 78 to 107 ms | 1 | | 120 |
| Extension at a scroll's rest, up or down | 80 to 101 ms | 2 | | +60, at most 240 |
| Jump into the history window (folded turns) | 93 to 100 ms | 2 | 36 | 81 |
| Return from the history window | 100 to 110 ms | 1 | 29 | 120 |
| Restore by anchor on reopening | 80 ms | 10 | 71 | 120 |
| Reopening without an anchor | 68 to 71 ms | 1 | 22 | 120 |

The long-session test, ten iterations: the jump held the main thread 121 to 142 ms and the send
that followed 105 to 189 ms.

The read row moves at most half a point across an extension. On the 30,000-row scroll path, an
extension parses and measures nothing on the main thread: the rows it adds are prepared off the
main actor before the wider window is mounted. Each extension and the scroll step after it draw the
session view at most three times.

Returning from the history window walks its 81 rows for display items once (162 row visits with the
events beside them); the live cache takes in only what arrived meanwhile.

## Fixes made while proving it

- The follow check reads AppKit's distance from the bottom on macOS. SwiftUI's scroll offset can run
  ahead of the clip view (72 points in the traced case) after the size-change anchor moves it, so
  SwiftUI's geometry read the bottom while output sat below the fold. When SwiftUI reads the bottom
  and AppKit does not, the check moves the clip view itself.
- A landing that ends releases the scroll position. SwiftUI re-applies a point position on the next
  content change, which put a read reply back where the jump landed it.
- A jump to a row merged into a group lands on the group's item, which is what the list scrolls to.
- An id scroll on a freshly mounted lazy stack can land dozens of items from its target, and asking
  again lands in the same place; an open wheel phase can also replace it outright. After one
  reissue, a landing whose target has no frame walks toward it: a first step of all but a viewport
  of the distance estimated from the rows on screen, then a viewport per tick. Restoring a saved
  position by anchor goes through this.
- A window extension clears follow, which the phase-less wheel of the tests left on: the follow
  check that ran when the extension's hold ended scrolled the list to the bottom.

## Opening after a tall table reply

In the four-item table fixture, the 60-row table's display item measured 6,896 points both before
and after its document position changed from 129 to 2,246 points. At the first landing the short
latest item ended at 9,327, followed by 14 points of spacing and the two-point bottom marker. The
stack reported 9,343 points in all. Later it reported 11,034 points with the reply views unmounted.
The clip tracked the new end, below the laid-out replies. The 200-row fixture showed the same
failure at 41,040 points, with the latest reply last seen near 35,256.

The lazy stack revised its estimate as its measured children changed. The bounded window kept the
same four items. Removing an empty turn footer reproduced the same first landing and blank end.
The prepared and cold openings reached the first landing with identical row heights and positions.
Preparation finished before the jump in the prepared opening and after the first landing in the
cold one.

Follow checks the last display item's frame before accepting the end of the document. On macOS it
compares the row's document position with the AppKit clip's viewport after subtracting the composer
inset. Two checks at a blank end start one landing with the last item's ID and a bottom anchor.
If an ID reissue lands within a tall reply, the walk approaches that reply's measured end before
estimating the remaining rows. If no row is on screen, the walk steps back into the mounted window.
The landing keeps its 16-tick limit and three ID reissues. A visible last item uses the existing
follow path without another scroll.

The unchanged cold 60-row opening recorded a 79.6 ms longest main-thread hold and 115.7 ms of
main-thread CPU. Three passing runs recorded holds of 327.1, 59.0 and 72.2 ms, and CPU of
127.8, 127.1 and 152.9 ms. The fixture drew four row bodies and measured two replies in every run.
The recovery raised the scroller body count from four to nine. The prose opening still drew three
scroller bodies in each paired run.

## Open failures

- A session that opens on one reply taller than the viewport can leave blank space below it: the
  stack's height estimate for that reply leaves the document too tall (674 points in the table case;
  in the paragraph case the document is 7,368 points with no reply view at its end). The same happens
  without the window. Recorded as a known issue in
  `sessionOpensAtTheEndOfAReplyTallerThanTheViewport`. The paragraph case reproduced in the
  follow recovery verification, while the single-table case passed that run.

## What cannot be proved offscreen

Whether the one layout pass before a hold's correction reaches the screen; trackpad momentum reaching a
window edge; whether a scroller-knob drag or keyboard paging reports scroll phases (if not, the rest check
never runs for them and the edge buttons are the way through); how long a real wheel mouse leaves the
phase open; frame rate while scrolling. iOS compiles from the same code and is not run.
