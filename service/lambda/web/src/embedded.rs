//! JSON files a function embeds with `include_bytes!` and reads in `const` items: a value the file holds is a constant
//! of the program, and a file that is not what the program reads is a compile error, never a failure at run time. The
//! TypeScript tests read the same files instead of the Rust sources, and the Mojo functions embed them too
//! (docs/design/mojo-mopm.md, section 5.1, decision D11).
//!
//! The reader takes the part of JSON these files use: objects, arrays, strings without escapes and whole numbers, with
//! white space between them. It refuses anything else: an escape or a control character in a string, a fraction or an
//! exponent, a leading zero, `true`, `false` or `null`, a value cut short, text after the value, a missing member or
//! element, a member asked for that is written twice. Each refusal is a panic with a fixed message, which in a `const`
//! item is the compile error that names it; every caller in the functions is a `const` item.

/// A value inside an embedded JSON document: the document and where the value starts.
#[derive(Clone, Copy, Debug)]
pub struct Json {
    doc: &'static [u8],
    at: usize,
}

impl Json {
    /// The document `doc`, one value with nothing but white space around it. The whole document is checked here.
    pub const fn new(doc: &'static [u8]) -> Json {
        let at = space(doc, 0);
        let end = space(doc, skip(doc, at));
        assert!(end == doc.len(), "embedded JSON: text after the value");
        Json { doc, at }
    }

    /// The member `key` of this object.
    pub const fn get(self, key: &str) -> Json {
        let doc = self.doc;
        assert!(doc[self.at] == b'{', "embedded JSON: not an object");
        let mut found: Option<usize> = None;
        let mut next = first(doc, self.at);
        while let Some(name) = next {
            let value = value_of(doc, name);
            if same_bytes(string_bytes(doc, name), key.as_bytes()) {
                assert!(found.is_none(), "embedded JSON: a member written twice");
                found = Some(value);
            }
            next = after(doc, skip(doc, value));
        }
        match found {
            Some(at) => Json { doc, at },
            None => panic!("embedded JSON: no such member"),
        }
    }

    /// The number of members of this object, or of elements of this array.
    pub const fn count(self) -> usize {
        let doc = self.doc;
        let object = doc[self.at] == b'{';
        assert!(
            object || doc[self.at] == b'[',
            "embedded JSON: not an object or an array"
        );
        let mut n = 0;
        let mut next = first(doc, self.at);
        while let Some(i) = next {
            n += 1;
            let value = if object { value_of(doc, i) } else { i };
            next = after(doc, skip(doc, value));
        }
        n
    }

    /// The element `index` of this array, counted from 0.
    pub const fn at(self, index: usize) -> Json {
        let doc = self.doc;
        assert!(doc[self.at] == b'[', "embedded JSON: not an array");
        let mut n = 0;
        let mut next = first(doc, self.at);
        while let Some(i) = next {
            if n == index {
                return Json { doc, at: i };
            }
            n += 1;
            next = after(doc, skip(doc, i));
        }
        panic!("embedded JSON: no such element")
    }

    /// This string's text.
    pub const fn as_str(self) -> &'static str {
        assert!(self.doc[self.at] == b'"', "embedded JSON: not a string");
        match core::str::from_utf8(string_bytes(self.doc, self.at)) {
            Ok(s) => s,
            Err(_) => panic!("embedded JSON: a string that is not UTF-8"),
        }
    }

    /// This whole number.
    pub const fn as_i64(self) -> i64 {
        let doc = self.doc;
        let mut i = self.at;
        let negative = doc[i] == b'-';
        assert!(
            negative || doc[i].is_ascii_digit(),
            "embedded JSON: not a whole number"
        );
        if negative {
            i += 1;
        }
        let mut n: i64 = 0;
        while i < doc.len() && doc[i].is_ascii_digit() {
            let digit = (doc[i] - b'0') as i64;
            let shifted = n.checked_mul(10);
            let next = match shifted {
                Some(m) if negative => m.checked_sub(digit),
                Some(m) => m.checked_add(digit),
                None => None,
            };
            n = match next {
                Some(v) => v,
                None => panic!("embedded JSON: a whole number out of range"),
            };
            i += 1;
        }
        n
    }
}

/// Whether `a` and `b` are the same text (`==` on `str` is not a `const fn`).
pub const fn same(a: &str, b: &str) -> bool {
    same_bytes(a.as_bytes(), b.as_bytes())
}

const fn same_bytes(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut i = 0;
    while i < a.len() {
        if a[i] != b[i] {
            return false;
        }
        i += 1;
    }
    true
}

/// The first position at or after `i` that is not white space.
const fn space(doc: &[u8], mut i: usize) -> usize {
    while i < doc.len() && matches!(doc[i], b' ' | b'\t' | b'\n' | b'\r') {
        i += 1;
    }
    i
}

/// The bytes `from..to` of `doc` (range indexing is not a `const fn`).
const fn bytes(doc: &'static [u8], from: usize, to: usize) -> &'static [u8] {
    let (_, tail) = doc.split_at(from);
    let (head, _) = tail.split_at(to - from);
    head
}

/// The text between the quotes of the string that starts at `i`, in a checked document.
const fn string_bytes(doc: &'static [u8], i: usize) -> &'static [u8] {
    bytes(doc, i + 1, skip_string(doc, i) - 1)
}

/// The first member (its name's quote) or element of the checked object or array at `at`, if it has one.
const fn first(doc: &[u8], at: usize) -> Option<usize> {
    let i = space(doc, at + 1);
    if doc[i] == b'}' || doc[i] == b']' {
        None
    } else {
        Some(i)
    }
}

/// The member or element after the one whose value ends at `end`, if there is one.
const fn after(doc: &[u8], end: usize) -> Option<usize> {
    let i = space(doc, end);
    if doc[i] == b',' {
        Some(space(doc, i + 1))
    } else {
        None
    }
}

/// Where the value of the member whose name starts at `name` starts, in a checked document.
const fn value_of(doc: &[u8], name: usize) -> usize {
    space(doc, space(doc, skip_string(doc, name)) + 1)
}

/// The end of the string that starts at `i` (its opening quote), past its closing quote.
const fn skip_string(doc: &[u8], i: usize) -> usize {
    let mut j = i + 1;
    while j < doc.len() && doc[j] != b'"' {
        assert!(doc[j] != b'\\', "embedded JSON: an escape in a string");
        assert!(
            doc[j] >= 0x20,
            "embedded JSON: a control character in a string"
        );
        j += 1;
    }
    assert!(
        j < doc.len(),
        "embedded JSON: the text ends inside a string"
    );
    j + 1
}

/// The end of the value that starts at `i`, which is checked on the way.
const fn skip(doc: &[u8], i: usize) -> usize {
    assert!(i < doc.len(), "embedded JSON: the text ends before a value");
    match doc[i] {
        b'"' => skip_string(doc, i),
        b'{' | b'[' => skip_list(doc, i),
        b'-' | b'0'..=b'9' => skip_number(doc, i),
        _ => panic!(
            "embedded JSON: a value that is not an object, an array, a string or a whole number"
        ),
    }
}

/// The end of the object or array that starts at `i`.
const fn skip_list(doc: &[u8], i: usize) -> usize {
    let close = if doc[i] == b'{' { b'}' } else { b']' };
    let mut j = space(doc, i + 1);
    if j < doc.len() && doc[j] == close {
        return j + 1;
    }
    loop {
        if close == b'}' {
            assert!(
                j < doc.len() && doc[j] == b'"',
                "embedded JSON: a member name that is not a string"
            );
            j = space(doc, skip_string(doc, j));
            assert!(
                j < doc.len() && doc[j] == b':',
                "embedded JSON: no colon after a member name"
            );
            j = space(doc, j + 1);
        }
        j = space(doc, skip(doc, j));
        assert!(
            j < doc.len(),
            "embedded JSON: the text ends inside an object or an array"
        );
        if doc[j] == close {
            return j + 1;
        }
        assert!(
            doc[j] == b',',
            "embedded JSON: no comma between two members or elements"
        );
        j = space(doc, j + 1);
    }
}

/// The end of the whole number that starts at `i`.
const fn skip_number(doc: &[u8], i: usize) -> usize {
    let start = if doc[i] == b'-' { i + 1 } else { i };
    let mut j = start;
    while j < doc.len() && doc[j].is_ascii_digit() {
        j += 1;
    }
    assert!(j > start, "embedded JSON: a minus sign without digits");
    assert!(
        doc[start] != b'0' || j - start == 1,
        "embedded JSON: a number with a leading zero"
    );
    assert!(
        j == doc.len() || !matches!(doc[j], b'.' | b'e' | b'E'),
        "embedded JSON: a number that is not whole"
    );
    j
}

#[cfg(test)]
#[path = "embedded_tests.rs"]
mod tests;
