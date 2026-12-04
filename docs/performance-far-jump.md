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

## Not measured yet

The Mac build host went to sleep before these were run:

- Extension at scroll rest and older pages: the cost per rest and per extension, and the read row's
  movement across an extension (far-jump cases 6 to 8).
- Returning from the history window with its own display cache (case 10).
- Restore by anchor only, and opening at latest without one.

## Open failures at the window step

- After a return to latest, output that arrives can be left 72 points below the fold in some rounds:
  AppKit's document is 72 points taller than the content SwiftUI's scroll geometry and the bottom
  marker's own frame describe, so the follow check sees the bottom and stops.
- Reopening a session whose saved anchor is a grouped tool item 281 points above the top: the item's
  frame is never recorded after the remount, and the landing ends after three reissues.
- `lazyTimelineFindsAnUnmountedReplyAndRestoresItsReadingPosition`: after a jump and a programmatic move
  of 83 points, an arriving row puts the read reply back where the jump landed it.

## What cannot be proved offscreen

Whether the one layout pass before a hold's correction reaches the screen; trackpad momentum reaching a
window edge; whether a scroller-knob drag or keyboard paging reports scroll phases (if not, the rest check
never runs for them and the edge buttons are the way through); how long a real wheel mouse leaves the
phase open; frame rate while scrolling. iOS compiles from the same code and is not run.
