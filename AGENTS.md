# Working in this repository

This app is its owner's daily tool. It stays open all day against daemons that hold hundreds of sessions and
conversations tens of thousands of rows long. A hang or a slow scroll costs more than a missing feature, so
performance and stability outrank everything else a change brings. Read this file before changing code, and read
`docs/performance-*.md` before touching the timeline, the sidebar or session switching.

## State is data, views draw it

- State lives in stores: plain `@Observable` model types that hold data and the functions that change it. A view
  reads a store and sends it intents. A view does not fetch, poll, decode, sort, filter, group or cache.
- Every piece of state has one owner. Do not copy store data into `@State` to edit it and write it back; `@State`
  is for what belongs to the view alone, such as focus, hover or an open popover.
- Derive in the store, once per change of the input, and store the result. A `body` that sorts, filters, groups,
  formats dates or measures text does that work on every pass.
- A store publishes a change only when the value differs. An `@Observable` property of an `Equatable` type skips
  an equal assignment by itself (Swift 6.3, checked 4 December 2026), so stored models are `Equatable` and a poll
  assigns the whole value. Two writes still notify when nothing changed: assigning a type that is not `Equatable`,
  and changing a collection in place (`agents[id] = agent`, `append`). Compare before those.
- Keep what one view reads small. A row reads its own row's value, not the whole collection, so one row changing
  redraws one row. Observation tracks a stored property as a whole: a `body` that reads `host.agents` to find one
  agent or to count runs again when any agent on that host changes. Split a store when unrelated views share it.
- A value put in the environment keeps its identity between passes: an object made once, or an `Equatable`
  value. A closure built in `body` is a new value on every pass and re-runs every view that reads the key.
- Identity is stable. A row's `id` comes from the data (a message id, a session id), never from an index or a new
  `UUID()` made during rendering.

## Rendering must terminate

- Never write state from inside a render or layout pass. `body`, a `Layout`, a `GeometryReader` closure, a
  preference callback and `onGeometryChange` may not set state that the same subtree reads. Each of those can make
  an update pass that never finishes, and the app sits at full CPU with no crash report.
- When a measured size must feed state, write it only when it changed by more than a point, and only when the
  size being measured cannot change because of that write. Measuring a container to size its content is safe;
  measuring something whose own size the write changes is a loop.
- An `onChange` handler must not set the value it observes, directly or through a store.
- Issue a programmatic scroll once, from an event (a send, a session opening, a button), outside the update pass.
  Do not issue one from `body`, from a geometry or scroll-geometry callback, or on every change of the row count
  or the content height. A lazy list's content height is an estimate that moves as rows are measured, so a scroll
  made in answer to a height change causes the next height change. When one scroll can land short, correct it
  from a task, a bounded number of times.
- Do not animate a change that arrives from the network. Animate what the person did. A programmatic scroll
  across a long lazy list is the exception: do not animate it even when the person asked for it, because each
  frame of the animation lays out rows the list has not measured.
- A row's recorded frame positions the list only when it agrees with the scroll offset it is read with: the
  row's top must fall inside the document, and must move when the offset moves. A row can leave the lazy stack
  without clearing its frame, and a correction computed from a frame that no longer updates moves the list by
  the same distance on every attempt.

## Long lists

- A list that can be long lays out only what is on screen: a `LazyVStack`, as the timeline uses, or a `List`,
  never a growing collection in a plain `VStack` or an eager `ForEach` inside a `ScrollView`. SwiftUI owns a
  lazy stack's row heights and estimates the ones it has not measured; do not write code that needs the content
  height to be exact. Those estimates are only safe over a short list: `scrollTo(id:)` to a row far from the
  mounted ones can lay out every row between in one pass, and whether it does depends on earlier scrolling the
  app cannot see. So a lazy stack whose data grows without limit is given a bounded window of it. The timeline
  mounts at most 240 display items (`TimelineWindow`), and a jump to an item outside the window replaces the
  window instead of scrolling to it. The window changes only from an event (a jump, a scroll coming to rest,
  items arriving), never from `body` or a geometry callback.
- What a row computes to draw itself (parsed Markdown, attributed text, measured text size) is cached by row id,
  content revision and width, in a cache with a size limit that outlives the row's view. A row scrolling back
  into view parses and measures nothing. Markdown parsing, image decoding and file reads never run on the scroll
  path: do them off the main actor when the content arrives.
- Work scales with what changed, not with the conversation's length. Appending one row must not rebuild, re-sort
  or re-measure the others. If a function walks the whole timeline, say why in a comment, and keep it off the main
  thread.
- "Jump to bottom" and "is at bottom" come from the scroll position the list already tracks. They do not scan
  rows.

## Work off the main thread

- Decoding, diffing, sorting, Markdown and syntax highlighting run off the main actor. The main actor receives a
  finished value and assigns it.
- Every `Task` a store starts has an owner that cancels it. A poll loop is started and stopped by the screen that
  draws its data, or by the main window when the data shows on every page (the sidebar's inbox count, worker
  names). A window-owned loop reads at its slow period unless its page is in front, and deciding whether a read
  is due scans and allocates nothing. A loop never runs twice for one store.
- No unbounded growth: a cache has a size limit and an eviction rule; a subscription is removed when its screen
  goes away.
- A network or plugin call can fail, time out or return nothing. The store holds that as a state the view can
  draw. A view never waits.

## Proving a change

- Put logic where a unit test reaches it: the store, not the view. A test covers each new state transition and
  each derived value.
- A change to the timeline, the sidebar or a list that polls states its cost in the commit message: what work
  runs per appended row, per poll and per frame of scrolling.
- A fix for a hang or a slowdown names the state that was written and the pass that read it, and adds a test that
  fails without the fix when the cause is a function a test can call. A layout or scroll fix is proved in the
  offscreen window harness (`AppTests/OffscreenWindow.swift`, as `AppTests/ScrollPerformanceTests.swift` uses
  it), which mounts real views in a window that never shows.
- Views that were only read and never rendered are named as such in the handoff.

## Scope

- Build on macOS; iOS must still compile. Text is an English source string with the Simplified Chinese translation
  the catalog requires (`docs/i18n.md`).
- The app is a client of daemons. It never installs, starts, stops or updates one.
- Add no package or library without the owner's word.
