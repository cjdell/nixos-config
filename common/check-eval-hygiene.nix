# CHECK — plain-eval assertion file: `nix eval --impure --raw -f` prints ok or throws; run by
# `just check-eval` and as `nix flake check`'s `checks.eval-hygiene`.
#
# AGENTS.md rule 8 ("never evaluate this repo through a path literal") and rule 21 ("never
# evaluate to find out what a change does") name a *command shape*, not a data table, so until
# 2026-12-15 nothing in this flake could refuse it. The receipt: an operator typed
# `nix eval --impure --expr '(builtins.getFlake (toString ./.)).checks.x86_64-linux.check-doc-pointers'`
# — `builtins.getFlake "/abs/path"` is a **`path:` flake reference**, so nix began copying the
# whole 7.7 GB working tree (`docs/nix-dev-workflow.md` measures it: 7.2 GB of build trees plus
# `.git` against 26 MB of tracked source) into the store **while holding the big lock**, making
# every later nix command look hung — and the attribute it was reaching for (`check-doc-pointers`)
# did not even exist; `flake.nix` registers the check as `doc-pointers`.
#
# WHAT IT CHECKS: no `builtins.getFlake` **fed a path** appears in the code of any `*.nix` or
# `*.just` file in the tree — a quoted absolute path (`"/` or `'/`), a path literal (`getFlake .`),
# or the `(toString ./. )` shape. `docs/nix-dev-workflow.md`'s escape hatch — `builtins.getFlake`
# of a **store path** from `nix flake metadata . --json | jq -r .path`, already copied, so
# instant — matches none of these needles and stays legal.
#
# WHAT IT CANNOT CHECK — know this before trusting a green run:
#
#   * **A human typing the command in a shell.** Nothing in a flake polices an interactive
#     invocation; this refuses the pattern *in committed tooling*, so rule 8 cannot silently be
#     baked into a script nobody re-reads. The hand-typed shape stays guarded only by the rule
#     text and by `just` being the documented surface.
#   * **Comment lines are exempt**, because the rules' own text and several file headers quote
#     the forbidden shape to warn about it (`machines/services2/strata.nix`,
#     `crates/whisper-ws/package.nix`, `common/check-census-rows.nix`) — a guard that flagged
#     those would be wrong. The exemption is per line (`builtins.split "\n"`, dropping lines
#     whose first non-space character is `#`), so it has a sharp edge: a call split across
#     lines, or a needle hiding behind an inline trailing `#`, is *not* caught.
#   * `target/`, `dist/`, `result` and the other names in `skip` below are not descended into,
#     so a scratch `.nix` inside a build tree is not scanned — and reading the working tree (not
#     only `git ls-files`) means a dirty tree's untracked scratch file *is* scanned, which is
#     intended: it is a rule-8 call waiting to be typed.
let
  root = ./..;

  # The directories a build can make huge and no rule-8 call can live in.
  skip = [".git" "target" "dist" "result" "node_modules" ".direnv" "__pycache__" ".venv"];

  endsWith = suffix: name:
    builtins.match ".*${builtins.replaceStrings ["."] ["\\."] suffix}$" name != null;

  collect = dir: rel: let
    entries = builtins.readDir dir;
  in
    builtins.concatMap (
      name: let
        kind = entries.${name};
        child = dir + "/${name}";
        childRel = rel + name;
      in
        if kind == "directory" && !builtins.elem name skip
        then collect child (childRel + "/")
        else if kind == "regular" && (endsWith ".nix" name || endsWith ".just" name)
        then [childRel]
        else []
    ) (builtins.attrNames entries);

  files = collect root "";

  has = sub: src: builtins.replaceStrings [sub] [""] src != src;

  # Lines whose first non-space character is `#` are the whole comment exemption; see the
  # header for what slips past it. (`builtins.match` is a *full-string* match, hence the `.*`.)
  codeLines = text:
    builtins.filter (l: builtins.match "[[:space:]]*#.*" l == null)
    (builtins.filter builtins.isString (builtins.split "\n" text));

  # Every needle is assembled with `+` so this file's own source never contains the contiguous
  # shape it hunts for — otherwise the guard flags itself on every run.
  needles = [
    ("builtins.getFlake " + "\"/")
    ("builtins.getFlake " + "'/")
    ("builtins.getFlake " + ".")
  ];

  # `builtins.getFlake (toString ./.)` — the exact 2026-12-15 shape: getFlake fed a
  # parenthesised path coercion, both halves on one line.
  compoundNeedle = "builtins.getFlake " + "(toString .";

  scan = rel: let
    lines = codeLines (builtins.readFile (root + "/${rel}"));
    hits =
      builtins.filter (n: builtins.any (l: has n l) lines) needles
      ++ (
        if
          builtins.any
          (l: has ("builtins.getFlake " + "(") l && has "toString " l && has "." l)
          lines
        then [compoundNeedle]
        else []
      );
  in {
    file = rel;
    ok = hits == [];
    inherit hits;
  };

  findings = builtins.map scan files;
  offenders = builtins.filter (f: !f.ok) findings;

  describe = f: "${f.file}: ${builtins.concatStringsSep ", " f.hits}";
in
  if offenders != []
  then builtins.throw "check-eval-hygiene: AGENTS.md rule 8 — `builtins.getFlake` of a path literal copies the whole working tree while holding the big lock; use the flake reference `.#` or a store path from `nix flake metadata` (see docs/nix-dev-workflow.md):\n${builtins.concatStringsSep "\n" (builtins.map describe offenders)}\n"
  else "ok\n"
