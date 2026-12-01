# PR 71 review

The description editor passes the host's script and style nonces to Leaf. The installed Leaf uses the script nonce on its bundle check and the style nonce on its loading stylesheet. The existing CSP adapter supplies the values in both the page and its nested LiveViews.

- **IMPROVEMENT - MEDIUM**. The routed test checked two renders after the LiveView connected. A regression confined to the initial HTTP response could pass both assertions. Check the GET response, then connect that same response and check the live render.
- **IMPROVEMENT - MEDIUM**. The source guard could credit a nonce lookup in another attribute on the same line. Limit the lookup to the attribute expression and cover adjacent attributes in the guard's tests.
- **BUG - MEDIUM**. The existing overview filter test scheduled work three days ago and looked for its chip in the current calendar month. Near a month boundary the chip can fall outside the grid. Give the fixture a known month and navigate to it before checking the chip.
