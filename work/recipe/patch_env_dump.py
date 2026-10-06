#!/usr/bin/env python3
"""One-shot patcher: add the knob registry + --env-dump + GHOSTLOCK_RECIPE to
the dace payload's main.c (round112, "make knobs discoverable").

Idempotent: refuses to run twice (checks for the marker).

  python patch_env_dump.py <path to main.c> <path to knob_table.c.txt>
"""
import sys
import io

TBL = (
    "/* ---------------------------------------------------------------------------\n"
    " * Runtime knob registry + --env-dump + GHOSTLOCK_RECIPE\n"
    " *\n"
    " * round112: this payload reads 60 GHOSTLOCK_* variables, but `--help` listed 2\n"
    " * and docs/ listed none, so the whole tuning surface was tribal knowledge that\n"
    " * had to be re-archaeologised from the C source every session.  That is how the\n"
    " * one genuinely load-bearing value -- GHOSTLOCK_W2_SECOND=realcred, the\n"
    " * same-page second shot -- got silently lost when the app was rewritten, and\n"
    " * why a whole ignition was spent re-discovering it.\n"
    " *\n"
    " * The table is generated from the source by work/recipe/gen_knobs.py\n"
    " * (see work/recipe/knobs.tsv); re-run it after adding a knob.\n"
    " * ------------------------------------------------------------------------- */\n"
    "{TABLE}\n"
    "\n"
    "/* Merge a key=value recipe file into the environment.\n"
    " *\n"
    " * Called from main() before dispatch so --env-dump and the exploit both see it.\n"
    " * An ALREADY-SET variable wins: the file supplies defaults, the caller supplies\n"
    " * the decision.  That ordering is what lets a harness do\n"
    " *     GHOSTLOCK_RECIPE=work/recipe/dace-5.15.144.env ./gl --dry-run\n"
    " * while still allowing a one-off override on the command line. */\n"
    "static void load_recipe_file(void) {\n"
    "  const char *path = getenv(\"GHOSTLOCK_RECIPE\");\n"
    "  if (!path || !*path) return;\n"
    "  FILE *fh = fopen(path, \"r\");\n"
    "  if (!fh) {\n"
    "    pr_warning(\"recipe: cannot open %s (%s)\\n\", path, strerror(errno));\n"
    "    return;\n"
    "  }\n"
    "  char line[512];\n"
    "  int applied = 0;\n"
    "  while (fgets(line, sizeof(line), fh)) {\n"
    "    char *hash = strchr(line, '#');\n"
    "    if (hash) *hash = 0;\n"
    "    char *p = line;\n"
    "    while (*p == ' ' || *p == '\\t') p++;\n"
    "    char *eq = strchr(p, '=');\n"
    "    if (!eq) continue;\n"
    "    *eq = 0;\n"
    "    char *k = p, *v = eq + 1;\n"
    "    char *ke = k + strlen(k);\n"
    "    while (ke > k && (ke[-1] == ' ' || ke[-1] == '\\t')) *--ke = 0;\n"
    "    while (*v == ' ' || *v == '\\t') v++;\n"
    "    char *ve = v + strlen(v);\n"
    "    while (ve > v && (ve[-1] == ' ' || ve[-1] == '\\t' ||\n"
    "                      ve[-1] == '\\r' || ve[-1] == '\\n'))\n"
    "      *--ve = 0;\n"
    "    if (!*k) continue;\n"
    "    if (getenv(k)) continue;   /* the caller's decision wins */\n"
    "    setenv(k, v, 0);\n"
    "    applied++;\n"
    "  }\n"
    "  fclose(fh);\n"
    "  pr_info(\"recipe: merged %d default(s) from %s (already-set vars kept)\\n\",\n"
    "          applied, path);\n"
    "}\n"
    "\n"
    "/* --env-dump: the whole tuning surface with effective values, and which of\n"
    " * them are still the payload's own defaults.  No kernel writes. */\n"
    "static void env_dump(void) {\n"
    "  const char *recipe = getenv(\"GHOSTLOCK_RECIPE\");\n"
    "  pr_info(\"[*] === env dump (no kernel writes) pid=%d ===\\n\", (int)getpid());\n"
    "  pr_info(\"[*] recipe file: %s\\n\", (recipe && *recipe) ? recipe : \"<unset>\");\n"
    "  int set = 0, total = 0;\n"
    "  for (int i = 0; g_knob_names[i]; i++) {\n"
    "    const char *v = getenv(g_knob_names[i]);\n"
    "    total++;\n"
    "    if (v) set++;\n"
    "    if (v)\n"
    "      pr_info(\"  %-30s = %s\\n\", g_knob_names[i], v);\n"
    "    else\n"
    "      pr_info(\"  %-30s   (unset -- payload default in force)\\n\", g_knob_names[i]);\n"
    "  }\n"
    "  pr_info(\"[*] %d/%d knobs set, %d left at payload defaults\\n\",\n"
    "          set, total, total - set);\n"
    "  pr_info(\"[*] registry with defaults+source lines: work/recipe/knobs.tsv\\n\");\n"
    "  pr_info(\"[*] === env dump done ===\\n\");\n"
    "  log_sync();\n"
    "}\n"
    "\n"
)

DISPATCH = (
    "  if (argc > 1 && strcmp(argv[1], \"--env-dump\") == 0) {\n"
    "    env_dump();\n"
    "    return 0;\n"
    "  }\n"
)

HELP_EXTRA = (
    "              \"  --env-dump     every GHOSTLOCK_* knob, its value, and its source\\n\"\n"
)

ENV_HELP = (
    "              \"env: GHOSTLOCK_RECIPE=<file>  merge key=value defaults (caller wins)\\n\"\n"
)


def main():
    path, tblpath = sys.argv[1], sys.argv[2]
    with io.open(path, encoding="utf-8") as fh:
        src = fh.read()
    if "g_knob_names" in src:
        print("already patched; nothing to do")
        return 0
    table = io.open(tblpath, encoding="utf-8").read().rstrip("\n")

    # 1. registry + loader + dump, just before run_exploit()
    anchor = "int run_exploit(int argc, char **argv) {"
    assert src.count(anchor) == 1
    src = src.replace(anchor, TBL.replace("{TABLE}", table) + anchor, 1)

    # 2. dispatch
    anchor = '  if (argc > 1 && strcmp(argv[1], "--gidprobe") == 0) {'
    assert src.count(anchor) == 1
    src = src.replace(anchor, DISPATCH + anchor, 1)

    # 3. known[] so the strict gate accepts it
    anchor = '"--seccomp-probe", "--gidprobe", "--sigsysexec",'
    assert src.count(anchor) == 1
    src = src.replace(anchor, '"--seccomp-probe", "--gidprobe", "--sigsysexec",\n'
                               '                                  "--env-dump",', 1)

    # 4. help text
    anchor = ('              "  --gidprobe     which set-gid syscalls the '
              'seccomp filter allows\\n"\n')
    assert src.count(anchor) == 1, repr(anchor)
    src = src.replace(anchor, anchor + HELP_EXTRA, 1)
    anchor = '              "env: GHOSTLOCK_W1_TARGET=<hex>'
    assert src.count(anchor) == 1
    src = src.replace(anchor, ENV_HELP + anchor, 1)

    # 5. load the recipe before anything can return early
    anchor = "  resolve_home_dir_only();\n"
    assert src.count(anchor) >= 1
    i = src.index(anchor)
    src = src[:i] + "  load_recipe_file();\n" + src[i:]

    with io.open(path, "w", encoding="utf-8") as fh:
        fh.write(src)
    print("patched %s" % path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
