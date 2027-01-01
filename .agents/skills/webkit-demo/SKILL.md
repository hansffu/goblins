---
name: webkit-demo
description: Show the interactive WebKit test chart inside a Goblins Emacs ACP conversation when the user asks to try the inline browser demo.
---

# Show the inline chart

Include this exact plain line in the assistant reply, with a blank line on either side. Leave it unformatted so Emacs can turn it into a button.

Toggle WebKit demo

Tell the user to click the line or press RET on it. Suggest enabling Python under Suites and clicking a run to pin its timings. The chart uses sample data and appears above the draft. The same button hides it.

If the button is missing, tell the user to load the checkout's [demo library](../../../emacs/goblins-acp-webkit-demo.el) with M-x load-file in graphical Emacs with WebKit, then run M-x goblins-acp-webkit-demo in the chat. New viewer buffers pick up the button automatically after loading the library.

For popup testing, compare Native and Page in Direct, Iframe and Relay. The two menus control the same range. Changing modes resets the chart. The green readout above the chart shows the pinned run and range received by the host page.
