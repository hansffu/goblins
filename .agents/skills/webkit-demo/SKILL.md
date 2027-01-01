---
name: webkit-demo
description: Show the interactive WebKit test chart inside a Goblins Emacs ACP conversation when the user asks to try the inline browser demo.
---

# Show the inline chart

For a request to show the demo, send only the following marker as the entire final assistant message, without code fences, punctuation or additional text.

[[goblins:webkit-demo]]

The headless ACP client recognizes the exact message when the turn completes. It stores a chart block and serves the bundled HTML on demand. Emacs offers Show chart at the block's position. A visible literal marker after completion means the session needs a new ACP client from this checkout.

For questions about the demo, answer normally. The chart uses sample data. Compare Native and Page in Direct, Iframe and Relay. The two menus control the same range. Changing modes resets the chart. The green readout shows the pinned run and range received by the host page. To try keyboard input, choose Edit run, type 129 and press Return. Escape or C-g cancels the edit.
