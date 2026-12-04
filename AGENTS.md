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
- A store publishes a change only when the value differs. A poll that returns the same list must not assign it
  again: compare first. Assigning an equal array still invalidates every view that reads it.
- Keep what one view reads small. A row reads its own row's value, not the whole collection, so one row changing
  redraws one row. Split a store when unrelated views share it.
- Identity is stable. A row's `id` comes from the data (a message id, a session id), never from an index or a new
  `UUID()` made during rendering.

## Rendering must terminate

- Never write state from inside a render or layout pass. `body`, a `Layout`, a `GeometryReader` closure, a
  preference callback and `onGeometryChange` may not set state that the same subtree reads. Each of those can make
  an update pass that never finishes, and the app sits at full CPU with no crash report.
- When a measured size must feed state, write it only when it changed by more than a point, and write it to state
  that the measured view does not read.
- An `onChange` handler must not set the value it observes, directly or through a store.
- Issue a programmatic scroll once, from an event (a send, a session opening), outside the update pass. Do not
  issue one from `body`, from a geometry callback, or on every change of the row count.
- Do not animate a change that arrives from the network. Animate what the person did.

## Long lists

- A list that can be long lays out only what is on screen. Use the timeline's existing windowed layout; do not put
  a growing collection in a plain `VStack` or an eager `ForEach` inside a `ScrollView`.
- Row height is measured once and cached by row id and width. Nothing on the scroll path measures text, parses
  Markdown, decodes an image or reads a file.
- Work scales with what changed, not with the conversation's length. Appending one row must not rebuild, re-sort
  or re-measure the others. If a function walks the whole timeline, say why in a comment, and keep it off the main
  thread.
- "Jump to bottom" and "is at bottom" come from the scroll position the list already tracks. They do not scan
  rows.

## Work off the main thread

- Decoding, diffing, sorting, Markdown and syntax highlighting run off the main actor. The main actor receives a
  finished value and assigns it.
- Every `Task` a store starts has an owner that cancels it. A poll loop is started and stopped by the screen that
  needs it, runs only while that screen is in front, and never runs twice for one store.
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
  fails without the fix when the cause is a function a test can call.
- Views that were only read and never rendered are named as such in the handoff.

## Scope

- Build on macOS; iOS must still compile. Text is an English source string with the Simplified Chinese translation
  the catalog requires (`docs/i18n.md`).
- The app is a client of daemons. It never installs, starts, stops or updates one.
- Add no package or library without the owner's word.
