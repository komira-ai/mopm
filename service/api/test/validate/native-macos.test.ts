import { validatePackage } from '../../src/validate';
import type { Verdict } from '../../src/validate';
import { checkMopm, checkNativeNames } from '../../src/validate/metadata';
import type { NativeDecl } from '../../src/validate/metadata';
import { buildConda } from './builder';

/**
 * A package's own shared native library with a `macos` pair: the metadata check of the pair, and which file each subdir's archive
 * must hold (the osx-* subdirs hold the macos file, every other subdir the `file`).
 */
const answer = (over: Record<string, unknown> = {}): Record<string, unknown> => ({
  id: 'answer',
  soname: 'libanswer.so',
  kind: 'shared',
  mode: 'load',
  file: '../libanswer.so',
  macos: { soname: 'libanswer.dylib', file: '../libanswer.dylib' },
  ...over,
});

function verdictOf(subdir: string, native: Record<string, unknown>, libs: string[]): Verdict {
  const b = buildConda({
    subdir,
    mopm: { native: [native] },
    pkgExtra: libs.map((l) => ({ path: `lib/${l}`, data: 'LIB' })),
  });
  return validatePackage(b.bytes, b.req);
}

const refusal = (v: Verdict): { rule: string; message: string; path?: string } => {
  if (v.ok) throw new Error('accepted, want a refusal');
  return { rule: v.rule, message: v.message, path: v.path };
};

const libPaths = (v: Verdict): string[] => {
  if (!v.ok) throw new Error(`refused: ${v.message}`);
  return v.facts.files.map((f) => f.path).filter((p) => p.startsWith('lib/lib'));
};

const manifest = (native: Record<string, unknown>) => ({ schema: 1, name: 'd', native: [native] });

describe('a shared native with a macos pair', () => {
  test('is accepted in linux-64, linux-aarch64 and osx-arm64 archives, each holding its own file', () => {
    expect(libPaths(verdictOf('linux-64', answer(), ['libanswer.so']))).toEqual(['lib/libanswer.so']);
    expect(libPaths(verdictOf('linux-aarch64', answer(), ['libanswer.so']))).toEqual(['lib/libanswer.so']);
    expect(libPaths(verdictOf('osx-arm64', answer(), ['libanswer.dylib']))).toEqual(['lib/libanswer.dylib']);
  });

  test('keeps the base soname in the metadata of both archives, which are the same bytes', () => {
    const linux = verdictOf('linux-64', answer(), ['libanswer.so']);
    const osx = verdictOf('osx-arm64', answer(), ['libanswer.dylib']);
    if (!linux.ok || !osx.ok) throw new Error('both accepted');
    expect(linux.facts.metadata.native[0].soname).toBe('libanswer.so');
    expect(osx.facts.metadata.native[0].soname).toBe('libanswer.so');
    expect(linux.facts.manifestSha256).toBe(osx.facts.manifestSha256);
  });

  test('is resolved like file: macos.file is a path under lib/, and the Linux claim in paths is unchanged', () => {
    const m = checkMopm(manifest(answer({ static_file: '../libanswer.a' })));
    expect(m.native[0].paths).toEqual(['lib/libanswer.so', 'lib/libanswer.a']);
    expect(m.native[0].macos).toEqual({ soname: 'libanswer.dylib', path: 'lib/libanswer.dylib' });
  });

  test('a null or absent macos is no macos', () => {
    expect(checkMopm(manifest(answer({ macos: null }))).native[0].macos).toBeUndefined();
    const plain = answer();
    delete plain.macos;
    expect(checkMopm(manifest(plain)).native[0].macos).toBeUndefined();
  });

  test('an osx-arm64 archive holding only the .so lacks the macos file', () => {
    expect(refusal(verdictOf('osx-arm64', answer(), ['libanswer.so']))).toEqual({
      rule: 'native_missing',
      message: "native 'answer' declares 'lib/libanswer.dylib', which the package does not contain",
      path: 'lib/libanswer.dylib',
    });
  });

  test('an osx-arm64 archive holding both files has the .so undeclared', () => {
    expect(refusal(verdictOf('osx-arm64', answer(), ['libanswer.dylib', 'libanswer.so']))).toEqual({
      rule: 'native_undeclared',
      message: "'lib/libanswer.so' is a native library the metadata does not declare",
      path: 'lib/libanswer.so',
    });
  });

  test('a linux-64 archive holding only the .dylib lacks the .so', () => {
    expect(refusal(verdictOf('linux-64', answer(), ['libanswer.dylib']))).toEqual({
      rule: 'native_missing',
      message: "native 'answer' declares 'lib/libanswer.so', which the package does not contain",
      path: 'lib/libanswer.so',
    });
  });

  test('a static archive beside it is claimed in every subdir, and is required in each', () => {
    const n = answer({ static_file: '../libanswer.a' });
    expect(libPaths(verdictOf('linux-64', n, ['libanswer.so', 'libanswer.a']))).toEqual(['lib/libanswer.so', 'lib/libanswer.a']);
    expect(libPaths(verdictOf('osx-arm64', n, ['libanswer.dylib', 'libanswer.a']))).toEqual(['lib/libanswer.dylib', 'lib/libanswer.a']);
    expect(refusal(verdictOf('osx-arm64', n, ['libanswer.dylib'])).path).toBe('lib/libanswer.a');
  });

  test('a native without macos is claimed by its file in an osx-arm64 archive too', () => {
    const n = { id: 'z', soname: 'libz.dylib', file: '../libz.dylib' };
    expect(libPaths(verdictOf('osx-arm64', n, ['libz.dylib']))).toEqual(['lib/libz.dylib']);
  });
});

describe('a macos pair that is refused', () => {
  const SHAPE = "<name>.mopm.json: native 'answer': 'macos' must be an object with 'soname' and 'file'";

  test.each([
    ['a string', 'libanswer.dylib'],
    ['a number', 3],
    ['false', false],
    ['an array', []],
    ['an empty object', {}],
    ['no file', { soname: 'libanswer.dylib' }],
    ['no soname', { file: '../libanswer.dylib' }],
    ['a soname that is not lib<name>.<suffix>', { soname: 'answer.dylib', file: '../libanswer.dylib' }],
    ['a soname that is not a string', { soname: 1, file: '../libanswer.dylib' }],
    ['a file that is not a string', { soname: 'libanswer.dylib', file: 1 }],
  ])('macos that is %s is not an object of a soname and a file', (_what, macos) => {
    expect(refusal(verdictOf('linux-64', answer({ macos }), ['libanswer.so']))).toEqual({ rule: 'manifest_schema', message: SHAPE, path: undefined });
  });

  test.each(['static', 'both'])('macos on kind %s is only for kind shared', (kind) => {
    const n = answer({ kind, static_file: '../libanswer.a' });
    expect(refusal(verdictOf('linux-64', n, ['libanswer.so', 'libanswer.a']))).toEqual({
      rule: 'manifest_schema',
      message: "<name>.mopm.json: native 'answer': 'macos' is only for kind shared",
      path: undefined,
    });
  });

  test.each(['libanswer.dylib', '/lib/libanswer.dylib', '../../libanswer.dylib', '../sub/libanswer.dylib'])('macos.file %s does not resolve to a file directly under lib/', (file) => {
    const v = verdictOf('linux-64', answer({ macos: { soname: 'libanswer.dylib', file } }), ['libanswer.so']);
    expect(refusal(v)).toEqual({
      rule: 'native_path',
      message: `native 'answer': '${file}' does not resolve to a file directly under lib/`,
      path: undefined,
    });
  });

  test('a macos file that does not fit the macos soname is refused, by the same rule as file', () => {
    const n = answer({ macos: { soname: 'libanswer.dylib', file: '../libother.dylib' } });
    expect(refusal(verdictOf('linux-64', n, ['libanswer.so', 'libother.dylib']))).toEqual({
      rule: 'native_path',
      message: "native 'answer': file 'libother.dylib' does not fit soname 'libanswer.dylib'",
      path: undefined,
    });
  });

  test('a versioned .so macos soname takes version suffixes, a .dylib one does not', () => {
    const decl = (soname: string, path: string): NativeDecl => ({
      id: 'z',
      soname: 'libz.so',
      kind: 'shared',
      mode: 'load',
      paths: [],
      sharedPath: 'lib/libz.so',
      macos: { soname, path },
    });
    expect(() => checkNativeNames(decl('libz.so.1', 'lib/libz.so.1.2'))).not.toThrow();
    expect(() => checkNativeNames(decl('libz.dylib', 'lib/libz.dylib.1'))).toThrow("native 'z': file 'libz.dylib.1' does not fit soname 'libz.dylib'");
  });
});
