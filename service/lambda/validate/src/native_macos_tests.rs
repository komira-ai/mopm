//! A package's own shared native library with a `macos` pair: which file each subdir's archive must hold. The archives are
//! built here, by hand, as a `.conda` of stored zip entries holding raw-block zstd frames of tars.

use serde_json::{json, Value};

use crate::{validate_package, PublishExpectation, RuleCode, ValidatorOptions, Verdict};

const BLOCK: usize = 512;

fn tar_entry(name: &str, data: &[u8]) -> Vec<u8> {
    let mut h = vec![0u8; BLOCK];
    h[..name.len()].copy_from_slice(name.as_bytes());
    h[100..107].copy_from_slice(b"0000644");
    h[124..135].copy_from_slice(format!("{:011o}", data.len()).as_bytes());
    h[156] = b'0';
    h[257..262].copy_from_slice(b"ustar");
    h[148..156].fill(b' ');
    let sum: u32 = h.iter().map(|b| u32::from(*b)).sum();
    h[148..155].copy_from_slice(format!("{sum:06o}\0").as_bytes());
    h[155] = b' ';
    let mut out = h;
    out.extend_from_slice(data);
    out.resize(out.len().div_ceil(BLOCK) * BLOCK, 0);
    out
}

fn tar(items: &[(&str, &[u8])]) -> Vec<u8> {
    let mut t: Vec<u8> = items.iter().flat_map(|(n, d)| tar_entry(n, d)).collect();
    t.extend_from_slice(&[0u8; 1024]);
    t
}

/// A zstd frame of one raw block (the data is far below 128 KiB).
fn zstd_frame(data: &[u8]) -> Vec<u8> {
    let mut out = vec![0x28, 0xb5, 0x2f, 0xfd, 0x00, 0x38];
    let header = 1u32 | ((data.len() as u32) << 3);
    out.extend_from_slice(&header.to_le_bytes()[..3]);
    out.extend_from_slice(data);
    out
}

fn zip(entries: &[(&str, Vec<u8>)]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut offsets = Vec::new();
    for (name, data) in entries {
        offsets.push(out.len() as u32);
        out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        out.extend_from_slice(&[20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0]);
        out.extend_from_slice(&crc32fast::hash(data).to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(name.len() as u16).to_le_bytes());
        out.extend_from_slice(&[0, 0]);
        out.extend_from_slice(name.as_bytes());
        out.extend_from_slice(data);
    }
    let cd = out.len() as u32;
    for ((name, data), off) in entries.iter().zip(&offsets) {
        out.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        out.extend_from_slice(&[20, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0x21, 0]);
        out.extend_from_slice(&crc32fast::hash(data).to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(name.len() as u16).to_le_bytes());
        out.extend_from_slice(&[0; 12]);
        out.extend_from_slice(&off.to_le_bytes());
        out.extend_from_slice(name.as_bytes());
    }
    let cd_size = out.len() as u32 - cd;
    out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    out.extend_from_slice(&[0, 0, 0, 0]);
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&cd_size.to_le_bytes());
    out.extend_from_slice(&cd.to_le_bytes());
    out.extend_from_slice(&[0, 0]);
    out
}

/// The `native` entry of the package of these tests: `answer`, a shared library loaded by its own package, with a macOS pair.
fn answer(extra: Value) -> Value {
    let mut n = json!({
        "id": "answer", "soname": "libanswer.so", "kind": "shared", "mode": "load", "file": "../libanswer.so",
        "macos": {"soname": "libanswer.dylib", "file": "../libanswer.dylib"}
    });
    for (k, v) in extra.as_object().expect("an object") {
        n[k] = v.clone();
    }
    n
}

/// A `.conda` of package `demo` for `subdir` whose metadata declares `native` and whose lib/ holds `libs`.
fn validate(subdir: &str, native: Value, libs: &[&str]) -> Verdict {
    let mopm =
        json!({"schema": 1, "name": "demo", "version": "1.0.0", "deps": [], "native": [native]})
            .to_string();
    let index = json!({
        "name": "mojo-demo", "version": "1.0.0", "build": "mojo1.0.0_0", "build_number": 0, "subdir": subdir,
        "depends": ["mojo-compiler ==1.0.0"]
    })
    .to_string();
    let mut pkg: Vec<(String, Vec<u8>)> = vec![
        ("lib/mojo/demo.mojoc".into(), b"MOJOC".to_vec()),
        ("lib/mojo/demo.mopm.json".into(), mopm.into_bytes()),
    ];
    pkg.extend(libs.iter().map(|l| (format!("lib/{l}"), b"LIB".to_vec())));
    let pkg_items: Vec<(&str, &[u8])> = pkg
        .iter()
        .map(|(n, d)| (n.as_str(), d.as_slice()))
        .collect();
    let info = tar(&[("info/index.json", index.as_bytes())]);
    let archive = zip(&[
        (
            "metadata.json",
            br#"{"conda_pkg_format_version": 2}"#.to_vec(),
        ),
        (
            "info-mojo-demo-1.0.0-mojo1.0.0_0.tar.zst",
            zstd_frame(&info),
        ),
        (
            "pkg-mojo-demo-1.0.0-mojo1.0.0_0.tar.zst",
            zstd_frame(&tar(&pkg_items)),
        ),
    ]);
    let expected = PublishExpectation {
        name: "demo".into(),
        version: "1.0.0".into(),
        subdir: subdir.into(),
        filename: "mojo-demo-1.0.0-mojo1.0.0_0.conda".into(),
        ..PublishExpectation::default()
    };
    validate_package(&archive, &expected, &ValidatorOptions::default())
}

/// The refusal of a verdict: its rule, message and path.
fn refusal(v: Verdict) -> (RuleCode, String, Option<String>) {
    match v {
        Verdict::Rejected(f) => (f.rule, f.message, f.path),
        Verdict::Accepted(_) => panic!("accepted, want a refusal"),
    }
}

fn lib_paths(v: &Verdict) -> Vec<String> {
    match v {
        Verdict::Accepted(f) => f
            .files
            .iter()
            .filter(|x| x.path.starts_with("lib/lib"))
            .map(|x| x.path.clone())
            .collect(),
        Verdict::Rejected(f) => panic!("refused: {}", f.message),
    }
}

#[test]
fn a_shared_native_with_a_macos_pair_is_accepted_in_a_linux_and_in_an_osx_archive() {
    let linux = validate("linux-64", answer(json!({})), &["libanswer.so"]);
    assert_eq!(lib_paths(&linux), ["lib/libanswer.so"]);
    let aarch = validate("linux-aarch64", answer(json!({})), &["libanswer.so"]);
    assert_eq!(lib_paths(&aarch), ["lib/libanswer.so"]);
    let osx = validate("osx-arm64", answer(json!({})), &["libanswer.dylib"]);
    assert_eq!(lib_paths(&osx), ["lib/libanswer.dylib"]);
    // The index record keeps the base soname and the metadata is the same in both archives.
    let (Verdict::Accepted(l), Verdict::Accepted(o)) = (&linux, &osx) else {
        panic!("both accepted");
    };
    assert_eq!(l.metadata.native[0].soname, "libanswer.so");
    assert_eq!(o.metadata.native[0].soname, "libanswer.so");
    assert_eq!(l.metadata, o.metadata);
    assert_eq!(l.manifest_sha256, o.manifest_sha256);
}

#[test]
fn an_osx_archive_holding_only_the_so_lacks_the_macos_file() {
    let (rule, msg, path) = refusal(validate("osx-arm64", answer(json!({})), &["libanswer.so"]));
    assert_eq!(rule, RuleCode::NativeMissing);
    assert_eq!(
        msg,
        "native 'answer' declares 'lib/libanswer.dylib', which the package does not contain"
    );
    assert_eq!(path.as_deref(), Some("lib/libanswer.dylib"));
}

#[test]
fn an_osx_archive_holding_both_files_has_the_so_undeclared() {
    let (rule, msg, path) = refusal(validate(
        "osx-arm64",
        answer(json!({})),
        &["libanswer.dylib", "libanswer.so"],
    ));
    assert_eq!(rule, RuleCode::NativeUndeclared);
    assert_eq!(
        msg,
        "'lib/libanswer.so' is a native library the metadata does not declare"
    );
    assert_eq!(path.as_deref(), Some("lib/libanswer.so"));
}

#[test]
fn a_linux_archive_holding_only_the_dylib_lacks_the_so() {
    let (rule, msg, path) = refusal(validate(
        "linux-64",
        answer(json!({})),
        &["libanswer.dylib"],
    ));
    assert_eq!(rule, RuleCode::NativeMissing);
    assert_eq!(
        msg,
        "native 'answer' declares 'lib/libanswer.so', which the package does not contain"
    );
    assert_eq!(path.as_deref(), Some("lib/libanswer.so"));
}

#[test]
fn a_static_archive_beside_the_shared_library_is_claimed_in_every_subdir() {
    let n = answer(json!({"static_file": "../libanswer.a"}));
    assert_eq!(
        lib_paths(&validate(
            "linux-64",
            n.clone(),
            &["libanswer.so", "libanswer.a"]
        )),
        ["lib/libanswer.so", "lib/libanswer.a"]
    );
    assert_eq!(
        lib_paths(&validate(
            "osx-arm64",
            n.clone(),
            &["libanswer.dylib", "libanswer.a"]
        )),
        ["lib/libanswer.dylib", "lib/libanswer.a"]
    );
    let (rule, _, path) = refusal(validate("osx-arm64", n, &["libanswer.dylib"]));
    assert_eq!(rule, RuleCode::NativeMissing);
    assert_eq!(path.as_deref(), Some("lib/libanswer.a"));
}

#[test]
fn a_native_without_macos_is_claimed_by_its_file_in_an_osx_archive_too() {
    let n = json!({"id": "z", "soname": "libz.dylib", "file": "../libz.dylib"});
    assert_eq!(
        lib_paths(&validate("osx-arm64", n, &["libz.dylib"])),
        ["lib/libz.dylib"]
    );
}

#[test]
fn a_macos_file_that_does_not_fit_its_soname_is_refused_in_the_archive_check() {
    let n = answer(json!({"macos": {"soname": "libanswer.dylib", "file": "../libother.dylib"}}));
    let (rule, msg, _) = refusal(validate("linux-64", n, &["libanswer.so", "libother.dylib"]));
    assert_eq!(rule, RuleCode::NativePath);
    assert_eq!(
        msg,
        "native 'answer': file 'libother.dylib' does not fit soname 'libanswer.dylib'"
    );
}

#[test]
fn a_macos_pair_that_is_malformed_or_on_a_static_library_is_refused_by_the_metadata_check() {
    let (rule, msg, _) = refusal(validate(
        "linux-64",
        answer(json!({"macos": "libanswer.dylib"})),
        &["libanswer.so"],
    ));
    assert_eq!(rule, RuleCode::ManifestSchema);
    assert_eq!(
        msg,
        "<name>.mopm.json: native 'answer': 'macos' must be an object with 'soname' and 'file'"
    );
    let n = answer(json!({"kind": "static", "static_file": "../libanswer.a"}));
    let (rule, msg, _) = refusal(validate("linux-64", n, &["libanswer.a"]));
    assert_eq!(rule, RuleCode::ManifestSchema);
    assert_eq!(
        msg,
        "<name>.mopm.json: native 'answer': 'macos' is only for kind shared"
    );
}
