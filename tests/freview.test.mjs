import { afterEach, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const REPO_ROOT = join(import.meta.dir, "..");
const FREVIEW_BIN = join(REPO_ROOT, "bin/freview");
const SCRIBE_BIN = join(REPO_ROOT, "bin/scribe");

const CLEAN_SARIF = JSON.stringify({
  version: "2.1.0",
  runs: [{ tool: { driver: { name: "fallow" } }, results: [] }],
});

const WARNING_SARIF = JSON.stringify({
  version: "2.1.0",
  runs: [
    {
      tool: { driver: { name: "fallow" } },
      results: [
        {
          ruleId: "complexity",
          level: "warning",
          message: { text: "high complexity" },
        },
      ],
    },
  ],
});

const FAILED_INVOCATION_SARIF = JSON.stringify({
  version: "2.1.0",
  runs: [
    {
      tool: { driver: { name: "fallow" } },
      results: [],
      invocations: [{ executionSuccessful: false }],
    },
  ],
});

const tempDirs = [];

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

function makeTempDir(prefix) {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

function writeFiles(root, files) {
  for (const [rel, content] of Object.entries(files)) {
    const full = join(root, rel);
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, content, "utf8");
  }
}

function makeStubBunx(scriptBody) {
  const binDir = makeTempDir("freview-stub-bin-");
  const bunxPath = join(binDir, "bunx");
  writeFileSync(
    bunxPath,
    `#!/usr/bin/env bash\nset -euo pipefail\n${scriptBody}\n`,
    "utf8",
  );
  chmodSync(bunxPath, 0o755);
  return binDir;
}

function runZsh(bin, args, opts = {}) {
  const res = spawnSync("zsh", [bin, ...args], {
    encoding: "utf8",
    cwd: opts.cwd ?? REPO_ROOT,
    env: opts.env ?? process.env,
  });
  if (res.error) throw res.error;
  return res;
}

function runFreviewWithStub(root, extraArgs, stubScript) {
  const binDir = makeStubBunx(stubScript);
  return runZsh(FREVIEW_BIN, ["--root", root, ...extraArgs], {
    env: {
      ...process.env,
      PATH: `${binDir}:${process.env.PATH ?? "/usr/bin:/bin"}`,
    },
  });
}

describe("freview CLI & gates", () => {
  test("validates CLI help, unknown options, missing/empty values, and missing root", () => {
    const help = runZsh(FREVIEW_BIN, ["--help"]);
    expect(help.status).toBe(0);
    expect(help.stdout).toContain("Usage: freview");

    expect(runZsh(FREVIEW_BIN, ["--bogus-flag"]).status).toBe(2);
    expect(runZsh(FREVIEW_BIN, ["--root"]).status).toBe(2);
    expect(runZsh(FREVIEW_BIN, ["--root="]).status).toBe(2);
    expect(runZsh(FREVIEW_BIN, ["--format"]).status).toBe(2);
    expect(runZsh(FREVIEW_BIN, ["--format="]).status).toBe(2);
    expect(
      runZsh(FREVIEW_BIN, [
        "--root",
        join(makeTempDir("freview-miss-"), "nope"),
      ]).status,
    ).toBe(2);
  });

  test("CI mode passes on clean empty SARIF, writes REVIEW.md, and narrows fallow-gate hook", () => {
    const repo = makeTempDir("freview-pass-");
    writeFiles(repo, {
      "src/index.js": "/** Module doc. */\nexport const ok = 1;\n",
      ".claude/hooks/fallow-gate.sh":
        "# Blocks Claude Code git commit and git push when fallow audit returns verdict fail.\n" +
        'if ! grep -Eq "git[[:space:]]+(commit|push)([[:space:]]|$)"; then exit 0; fi\n',
    });

    const res = runFreviewWithStub(
      repo,
      ["--ci"],
      `
case " $* " in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *" health "*|*" audit "*|*" dead-code "*|*" dupes "*)
    printf '%s\\n' '${CLEAN_SARIF}'
    exit 1
    ;;
esac
exit 0
`,
    );

    expect(res.status).toBe(0);
    expect(existsSync(join(repo, "REVIEW.md"))).toBe(true);
    const hook = readFileSync(
      join(repo, ".claude/hooks/fallow-gate.sh"),
      "utf8",
    );
    expect(hook).toContain("git[[:space:]]+push([[:space:]]|$)");
    expect(hook).not.toContain("(commit|push)");
  });

  test("CI mode fails closed when SARIF health reports warning findings", () => {
    const repo = makeTempDir("freview-sarif-warn-");
    writeFiles(repo, { "src/index.js": "/** Doc. */\nexport const ok = 1;\n" });

    const res = runFreviewWithStub(
      repo,
      ["--ci"],
      `
case "$*" in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *" health "*)
    if [[ "$*" == *"--format sarif"* ]]; then
      printf '%s\\n' '${WARNING_SARIF}'
    else
      printf 'Health warning: complexity exceeded\\n'
    fi
    exit 1
    ;;
  *)
    printf '%s\\n' '${CLEAN_SARIF}'
    exit 0
    ;;
esac
`,
    );

    expect(res.status).toBe(1);
    expect(res.stdout).toContain("Health warning: complexity exceeded");
  });

  test("CI mode fails closed on failed SARIF invocation or non-JSON tool crash", () => {
    const repo = makeTempDir("freview-sarif-err-");
    writeFiles(repo, { "src/index.js": "/** Doc. */\nexport const ok = 1;\n" });

    const invFail = runFreviewWithStub(
      repo,
      ["--ci"],
      `
case " $* " in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *" audit "*)
    printf '%s\\n' '${FAILED_INVOCATION_SARIF}'
    exit 1
    ;;
  *)
    printf '%s\\n' '${CLEAN_SARIF}'
    exit 0
    ;;
esac
`,
    );
    expect(invFail.status).toBe(1);

    const crashFail = runFreviewWithStub(
      repo,
      ["--ci"],
      `
case " $* " in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *" dead-code "*)
    printf 'Error: unexpected fallow crash\\n'
    exit 1
    ;;
  *)
    printf '%s\\n' '${CLEAN_SARIF}'
    exit 0
    ;;
esac
`,
    );
    expect(crashFail.status).toBe(1);
  });

  test("non-SARIF health section rejects uppercase Error and command-not-found crashes", () => {
    const repo = makeTempDir("freview-health-err-");
    writeFiles(repo, { "src/index.js": "/** Doc. */\nexport const ok = 1;\n" });

    const upperErr = runFreviewWithStub(
      repo,
      ["--format", "human"],
      `
case "$*" in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *" health "*)
    printf 'Error: unable to analyze project\\n'
    exit 1
    ;;
  *) exit 0 ;;
esac
`,
    );
    expect(upperErr.status).toBe(1);

    const cmdNotFound = runFreviewWithStub(
      repo,
      ["--format", "human"],
      `
case "$*" in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *" health "*)
    printf 'zsh: command not found: fallow\\n'
    exit 127
    ;;
  *) exit 0 ;;
esac
`,
    );
    expect(cmdNotFound.status).toBe(1);

    const cleanInfo = runFreviewWithStub(
      repo,
      ["--format", "human"],
      `
case "$*" in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *" health "*)
    printf 'Health score: 95/100\\n'
    exit 1
    ;;
  *) exit 0 ;;
esac
`,
    );
    expect(cleanInfo.status).toBe(0);
  });

  test("observability gate works under a parent build/ directory, skips nested node_modules/dist, and blocks --ci", () => {
    const outer = makeTempDir("freview-obs-");
    const appDir = join(outer, "build", "next-app");
    writeFiles(appDir, {
      "package.json": JSON.stringify({
        name: "demo-next",
        dependencies: { next: "15.0.0" },
      }),
      "src/page.ts": "/** Page. */\nexport const page = 1;\n",
      "node_modules/fake/index.js":
        "withSentryConfig posthog.init PostHogProvider SENTRY_DSN POSTHOG_KEY POSTHOG_HOST",
      "dist/bundle.js":
        "withSentryConfig posthog.init PostHogProvider SENTRY_DSN POSTHOG_KEY POSTHOG_HOST",
    });

    const failRes = runFreviewWithStub(
      appDir,
      ["--ci"],
      `
case "$*" in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *) printf '%s\\n' '${CLEAN_SARIF}'; exit 0 ;;
esac
`,
    );
    expect(failRes.status).toBe(1);
    expect(failRes.stdout).toContain(
      "FAIL: observability coverage gate failed",
    );
    expect(failRes.stdout).toContain(
      "Next.js: missing @sentry/nextjs dependency",
    );

    writeFiles(appDir, {
      "package.json": JSON.stringify({
        name: "demo-next",
        dependencies: {
          next: "15.0.0",
          "@sentry/nextjs": "8.0.0",
          "posthog-js": "1.0.0",
        },
      }),
      "next.config.mjs":
        "/** Config. */\nexport default withSentryConfig({});\n",
      "instrumentation.ts":
        "/** Server sentry. */\nexport const dsn = process.env.NEXT_PUBLIC_SENTRY_DSN;\n",
      "instrumentation-client.ts":
        "/** Client telemetry. */\nexport const init = () => posthog.init(process.env.NEXT_PUBLIC_POSTHOG_KEY, { api_host: process.env.NEXT_PUBLIC_POSTHOG_HOST });\n",
      "src/provider.tsx":
        "/** Provider. */\nexport const AppProvider = () => PostHogProvider;\n",
    });

    const passRes = runFreviewWithStub(
      appDir,
      ["--ci"],
      `
case "$*" in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *) printf '%s\\n' '${CLEAN_SARIF}'; exit 0 ;;
esac
`,
    );
    expect(passRes.status).toBe(0);
  });

  test("observability gate matches signals spanning 64 KiB chunk boundaries", () => {
    const repo = makeTempDir("freview-obs-chunk-");
    const pad = "a".repeat(65530);
    writeFiles(repo, {
      "package.json": JSON.stringify({
        name: "chunk-next",
        dependencies: {
          next: "15.0.0",
          "@sentry/nextjs": "8.0.0",
          "posthog-js": "1.0.0",
        },
      }),
      "next.config.mjs": `/** Config. */\n// ${pad}withSentryConfig\nexport default {};\n`,
      "instrumentation.ts": `/** Server. */\n// ${pad}NEXT_PUBLIC_SENTRY_DSN\nexport const s = 1;\n`,
      "instrumentation-client.ts": `/** Client. */\n// ${pad}posthog.init\n// ${pad}NEXT_PUBLIC_POSTHOG_KEY\n// ${pad}NEXT_PUBLIC_POSTHOG_HOST\nexport const c = 1;\n`,
      "src/provider.tsx": `/** Provider. */\n// ${pad}PostHogProvider\nexport const p = 1;\n`,
    });

    const res = runFreviewWithStub(
      repo,
      ["--ci"],
      `
case "$*" in
  *" init "*|*" setup-hooks "*) exit 0 ;;
  *) printf '%s\\n' '${CLEAN_SARIF}'; exit 0 ;;
esac
`,
    );
    expect(res.status).toBe(0);
  });

  test("refuses symlinked REVIEW.md and symlinked fallow-gate.sh", () => {
    const repo = makeTempDir("freview-sym-");
    const target = join(makeTempDir("freview-target-"), "victim.txt");
    writeFileSync(target, "untouched", "utf8");
    symlinkSync(target, join(repo, "REVIEW.md"));

    const reviewSym = runFreviewWithStub(repo, ["--format", "human"], "exit 0");
    expect(reviewSym.status).toBe(1);
    expect(reviewSym.stderr).toContain(
      "refusing to overwrite symlinked report path",
    );
    expect(readFileSync(target, "utf8")).toBe("untouched");

    rmSync(join(repo, "REVIEW.md"));
    mkdirSync(join(repo, ".claude/hooks"), { recursive: true });
    symlinkSync(target, join(repo, ".claude/hooks/fallow-gate.sh"));
    writeFiles(repo, { "src/index.js": "/** Doc. */\nexport const ok = 1;\n" });

    const hookSym = runFreviewWithStub(repo, ["--format", "human"], "exit 0");
    expect(hookSym.status).toBe(1);
    expect(readFileSync(target, "utf8")).toBe("untouched");
  });
});

describe("scribe CLI & auditing", () => {
  test("validates flags, version, help, threshold bounds, invalid format, and missing paths", () => {
    const ver = runZsh(SCRIBE_BIN, ["--version"]);
    expect(ver.status).toBe(0);
    expect(ver.stdout.trim()).toBe("scribe 1.0.0");

    const help = runZsh(SCRIBE_BIN, ["--help"]);
    expect(help.status).toBe(0);
    expect(help.stdout).toContain("Usage: scribe");

    expect(runZsh(SCRIBE_BIN, ["--root"]).status).toBe(2);
    expect(runZsh(SCRIBE_BIN, ["--root="]).status).toBe(2);
    expect(runZsh(SCRIBE_BIN, ["--threshold", "101"]).status).toBe(2);
    expect(runZsh(SCRIBE_BIN, ["--threshold", "abc"]).status).toBe(2);
    expect(runZsh(SCRIBE_BIN, ["--format", "bogus"]).status).toBe(2);
    expect(
      runZsh(SCRIBE_BIN, [
        "--root",
        join(makeTempDir("scribe-miss-"), "missing"),
      ]).status,
    ).toBe(2);
  });

  test("renders all formats, supports --sarif-file, refuses symlinked --sarif-file, and falls back without shasum", () => {
    const repo = makeTempDir("scribe-formats-");
    writeFiles(repo, {
      "a.ts": "export const missingDoc = 1;\n",
      "b.py": '"""Doc."""\ndef ok():\n    return 1\n',
    });

    const jsonRes = runZsh(SCRIBE_BIN, [
      "--root",
      repo,
      "--format",
      "json",
      "--explain",
    ]);
    expect(jsonRes.status).toBe(1);
    const jsonData = JSON.parse(jsonRes.stdout);
    expect(jsonData.total).toBe(2);
    expect(jsonData.documented).toBe(1);
    expect(jsonData.missing).toBe(1);
    expect(jsonData.findings[0].symbol).toBe("missingDoc");

    const thresholdRes = runZsh(SCRIBE_BIN, [
      "--root",
      repo,
      "--threshold",
      "50",
      "--format",
      "compact",
    ]);
    expect(thresholdRes.status).toBe(0);
    expect(thresholdRes.stdout.trim()).toBe("ok docstrings 50.00% 1/2");

    const sarifOut = join(repo, "out.sarif");
    const badgeRes = runZsh(SCRIBE_BIN, [
      "--root",
      repo,
      "--format",
      "badge",
      "--sarif-file",
      sarifOut,
    ]);
    expect(badgeRes.status).toBe(1);
    expect(JSON.parse(badgeRes.stdout).color).toBe("red");
    expect(
      JSON.parse(readFileSync(sarifOut, "utf8")).runs[0].results.length,
    ).toBe(1);

    const mdRes = runZsh(SCRIBE_BIN, [
      "--root",
      repo,
      "--format",
      "markdown",
      "--explain",
    ]);
    expect(mdRes.status).toBe(1);
    expect(mdRes.stdout).toContain("### Docstring Coverage");

    // Restricted PATH without /usr/bin/core_perl (shasum) exercises sha1sum fallback.
    const restrictedBin = makeTempDir("scribe-noshasum-");
    for (const tool of [
      "zsh",
      "awk",
      "find",
      "sort",
      "sha1sum",
      "python3",
      "grep",
      "mktemp",
      "rm",
    ]) {
      const found = spawnSync("which", [tool], {
        encoding: "utf8",
      }).stdout.trim();
      if (found) symlinkSync(found, join(restrictedBin, tool));
    }
    const ccRes = runZsh(
      SCRIBE_BIN,
      ["--root", repo, "--format", "codeclimate"],
      {
        env: { ...process.env, PATH: restrictedBin },
      },
    );
    expect(ccRes.status).toBe(1);
    const issues = JSON.parse(ccRes.stdout);
    expect(issues.length).toBe(1);
    expect(issues[0].fingerprint).toMatch(/^[0-9a-f]{40,}$/);

    const victim = join(makeTempDir("scribe-victim-"), "keep.txt");
    writeFileSync(victim, "keep", "utf8");
    const symSarif = join(repo, "link.sarif");
    symlinkSync(victim, symSarif);
    const symRes = runZsh(SCRIBE_BIN, [
      "--root",
      repo,
      "--sarif-file",
      symSarif,
    ]);
    expect(symRes.status).toBe(1);
    expect(readFileSync(victim, "utf8")).toBe("keep");
  });

  test("honors JSONC .fallowrc.json ignorePatterns for both sub-roots and external roots, plus fixture .gitignore", () => {
    const outer = makeTempDir("scribe-scope-");
    const sub = join(outer, "sub");
    writeFiles(sub, {
      ".fallowrc.json": [
        "{",
        '  "$schema": "https://raw.githubusercontent.com/fallow-rs/fallow/main/schema.json",',
        "  // Ignore generated directory",
        '  "ignorePatterns": ["generated/**",],',
        "}",
      ].join("\n"),
      "generated/auto.ts": "export const gen = 1;\n",
      "src/ok.ts": "/** Doc. */\nexport const ok = 1;\n",
    });

    // Test --root "$PWD/sub" (strip root prefix BEFORE $PWD)
    const subRes = runZsh(SCRIBE_BIN, ["--root", sub, "--format", "json"], {
      cwd: outer,
    });
    expect(subRes.status).toBe(0);
    expect(JSON.parse(subRes.stdout).total).toBe(1);

    // Test --root /tmp/other from REPO_ROOT
    const extRes = runZsh(SCRIBE_BIN, ["--root", sub, "--format", "json"], {
      cwd: REPO_ROOT,
    });
    expect(extRes.status).toBe(0);
    expect(JSON.parse(extRes.stdout).total).toBe(1);

    // Test .gitignore inside external git repo root
    const gitRepo = makeTempDir("scribe-git-");
    spawnSync("git", ["init", "-q"], { cwd: gitRepo });
    writeFiles(gitRepo, {
      ".gitignore": "ignored_dir/\n",
      "ignored_dir/skip.ts": "export const skipped = 1;\n",
      "src/ok.ts": "/** Doc. */\nexport const ok = 1;\n",
    });
    const gitRes = runZsh(SCRIBE_BIN, ["--root", gitRepo, "--format", "json"], {
      cwd: REPO_ROOT,
    });
    expect(gitRes.status).toBe(0);
    expect(JSON.parse(gitRes.stdout).total).toBe(1);
  });

  test("handles root directory named build/ and preserves executable mode with --fix", () => {
    const outer = makeTempDir("scribe-build-");
    const buildRoot = join(outer, "build");
    writeFiles(buildRoot, {
      "tool.sh": "#!/usr/bin/env bash\nhelper() {\n  echo ok\n}\n",
    });
    const scriptPath = join(buildRoot, "tool.sh");
    chmodSync(scriptPath, 0o755);

    const before = runZsh(SCRIBE_BIN, [
      "--root",
      buildRoot,
      "--format",
      "json",
    ]);
    expect(before.status).toBe(1);
    expect(JSON.parse(before.stdout).missing).toBe(1);

    const fixed = runZsh(SCRIBE_BIN, [
      "--fix",
      "--root",
      buildRoot,
      "--format",
      "json",
    ]);
    expect(fixed.status).toBe(0);
    expect(statSync(scriptPath).mode & 0o777).toBe(0o755);
    const lines = readFileSync(scriptPath, "utf8").split("\n");
    expect(lines[0]).toBe("#!/usr/bin/env bash");
    expect(lines[1]).toStartWith("## ");

    // Single-file positional argument must audit the file rather than returning 0 symbols.
    const singleFile = join(buildRoot, "single.ts");
    writeFileSync(singleFile, "export const lonely = 1;\n", "utf8");
    const singleRes = runZsh(SCRIBE_BIN, ["--format", "json", singleFile]);
    expect(singleRes.status).toBe(1);
    const singleReport = JSON.parse(singleRes.stdout);
    expect(singleReport.total).toBe(1);
    expect(singleReport.missing).toBe(1);
  });

  test("batches multi-file git repos, empty files, and filenames containing '=' accurately", () => {
    const repo = makeTempDir("scribe-batch-");
    spawnSync("git", ["init", "-q"], { cwd: repo });
    writeFiles(repo, {
      ".gitignore": "ignored/\n",
      "ignored/skip.ts": "export const skipped = 1;\n",
      "src/empty.ts": "",
      "src/doc.ts": "/** Module doc. */\nexport const ok = 1;\n",
      "src/a=b.ts": "export const eqSym = 2;\n",
      "src/miss.ts": "export function needDoc() {\n  return 3;\n}\n",
    });

    const jsonRes = runZsh(SCRIBE_BIN, [
      "--root",
      repo,
      "--format",
      "json",
      "--explain",
    ]);
    expect(jsonRes.status).toBe(1);
    const report = JSON.parse(jsonRes.stdout);
    expect(report.total).toBe(3);
    expect(report.documented).toBe(1);
    expect(report.missing).toBe(2);
    expect(report.findings.map((f) => f.symbol).sort()).toEqual([
      "eqSym",
      "needDoc",
    ]);

    const sarifRes = runZsh(SCRIBE_BIN, ["--root", repo, "--format", "sarif"]);
    expect(sarifRes.status).toBe(1);
    expect(JSON.parse(sarifRes.stdout).runs[0].results.length).toBe(2);

    const fixRes = runZsh(SCRIBE_BIN, [
      "--fix",
      "--root",
      repo,
      "--format",
      "json",
    ]);
    expect(fixRes.status).toBe(0);
    expect(JSON.parse(fixRes.stdout).documented).toBe(3);
  });
});
