"""`mopm_web`: the website layer of the Mojo registry functions.

Written step by step in the order of docs/design/mojo-mopm.md, section 6.

Modules:
  - envelope.mojo : `error_body`, the body `{"error": {"code", "message",
                    "hint"}}` of an error answer, byte for byte as the Rust
                    crate service/lambda/web writes it.

The public API takes and returns owned values only (`String`); no pointers.
"""

from .envelope import error_body
