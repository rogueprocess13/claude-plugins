#!/usr/bin/env bash
# prescan-ui-routes.sh — build a frontend repo's UI route map (ui-routes.md)
# from its route files (app-knowledge-in-wiki, ui-route-map spec, design D7).
#
# Reads Angular only. A file is read when it imports `@angular/router` and is
# a route file by name (`*.route.ts`, `*.routes.ts`, `*-routing.module.ts`)
# or declares routes (`RouterModule.forRoot/forChild`, `provideRouter`, a
# `Route`/`Routes` value): so plain JHipster `*.module.ts` files are read too.
# `*.spec.ts` files and dependency/build trees are never read. A route is an
# object literal with a `path:` key. Routes are found through:
#   - route lists: `RouterModule.forRoot/forChild(...)` and `provideRouter`
#     arguments, `const X[: Routes] = [...]` / `= {...}`, `export default`,
#     and `children: [...]` / `children: X`;
#   - names in a list (`[auditsRoute]`, `forChild(bodyRoute)`, `...xRoutes`),
#     resolved to the const in the same file or, through its `import`, in the
#     imported file (relative or `app/...` path);
#   - `loadChildren: () => import('<file>')`: the file's own route lists, or
#     the const the `.then(m => m.X)` names, or its default export, mounted
#     under the route's path.
# Each route is listed under every path it is mounted at. A list nothing
# mounts or names is a root: in a file no `loadChildren` loads, a
# `forRoot`/`provideRouter` list, a `forChild` list of a module some file
# imports (an eager import: a module nothing imports or loads is dead code
# and its routes are not listed), and a const no list names.
#
#   Path        full path from the root; `path: ''` adds nothing. A `path:`
#               given as a constant shows as `{NAME}`.
#   Component   `component:`; else the symbol `loadComponent` imports; else
#               `redirect to <target>`; else `lazy: <symbol or file>` for a
#               `loadChildren` that does not resolve; else `-`. A named
#               outlet adds ` (outlet: <name>)`. A route with no component
#               and no redirect whose children or mount resolve is not a row
#               of its own: its children are.
#   Authorities `data: { authorities: [...] }` (JHipster style). `Authority.X`
#               is shown as the enum's string (`ROLE_ADMIN`) when the enum is
#               found through an import, else as written. A route with no
#               `authorities` key inherits its parent's (also across a
#               mount); an explicit `authorities: []` means none. `-` when
#               none.
#   Source      repo-relative path of the file that holds the route object.
#
# Rows are sorted (LC_ALL=C) by path, source, component, authorities, and
# duplicates dropped, so the same code gives the same file. No model call, no
# network, no git. Routes built at run time are not listed.
#
# A frontend whose routes this script cannot read (React Router, Next.js, Vue
# router, found through package.json or next.config.*) is reported as
# `unsupported` with its name; a repo with no route files as `none`. Both
# write nothing and remove a ui-routes.md an earlier run wrote at --out, so a
# map never outlives its route files.
#
# Usage: prescan-ui-routes.sh --repo <path> [--out <file>]
#   --out    write the map there and print, one per line:
#              UI_ROUTES_STATUS=written|none|unsupported
#              UI_ROUTES_FRAMEWORK=angular|react-router|next|vue-router|none
#              UI_ROUTES_COUNT=<rows>
#              UI_ROUTES_FILES=<route files read>
#   (none)   print the map to stdout; nothing when there is no map.
# Exit: 0 (every status above), 2 usage or repo not found.
set -eo pipefail

_UR_PRUNE=(.git .ticket-auto .verify-worktrees .claude node_modules dist build out target .angular .next .nuxt coverage .cache vendor bower_components)

_UR_TMP=""
_ur_cleanup() { [ -z "$_UR_TMP" ] || rm -rf "$_UR_TMP"; }

_ur_usage() {
  sed -n '52,59p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

# Every repo-relative *.ts file outside the pruned trees and spec files.
_ur_ts_files() {
  local repo="$1" prune=() d f
  for d in "${_UR_PRUNE[@]}"; do
    [ "${#prune[@]}" -eq 0 ] || prune+=(-o)
    prune+=(-name "$d")
  done
  while IFS= read -r -d '' f; do
    printf '%s\n' "${f#"$repo"/}"
  done < <(find "$repo" \( -type d \( "${prune[@]}" \) -prune \) -o \
    -type f -name '*.ts' ! -name '*.spec.ts' ! -name '*.d.ts' -print0 2>/dev/null) | LC_ALL=C sort
}

# The route files among them (see the header).
_ur_route_files() { # <repo> <ts list>
  local repo="$1" f
  while IFS= read -r f; do
    grep -q '@angular/router' "$repo/$f" 2>/dev/null || continue
    case "$f" in
    *.route.ts | *.routes.ts | *-routing.module.ts) ;;
    *) grep -qE '(RouterModule\.for(Root|Child)|provideRouter|(^|[^A-Za-z_])Routes?([^A-Za-z_]|$))' "$repo/$f" 2>/dev/null || continue ;;
    esac
    printf '%s\n' "$f"
  done <"$2"
}

# A frontend framework this script cannot read, or nothing.
_ur_other_framework() {
  local repo="$1" pj
  if [ -n "$(find "$repo" -maxdepth 3 \( -name node_modules -prune \) -o -type f -name 'next.config.*' -print -quit 2>/dev/null)" ]; then
    echo next
    return 0
  fi
  while IFS= read -r pj; do
    if grep -q '"next"[[:space:]]*:' "$pj" 2>/dev/null; then
      echo next
      return 0
    fi
    if grep -q '"react-router' "$pj" 2>/dev/null; then
      echo react-router
      return 0
    fi
    if grep -q '"vue-router"' "$pj" 2>/dev/null; then
      echo vue-router
      return 0
    fi
  done < <(find "$repo" -maxdepth 3 \( -name node_modules -prune \) -o -type f -name package.json -print 2>/dev/null | LC_ALL=C sort)
  return 0
}

# Stage 1: one .ts file -> tab-separated records (POSIX awk; a tokenizer of
# strings, identifiers and punctuation, comments dropped, feeds a
# bracket-stack walk):
#   N src nid path comp auth hasauth lazyspec lazysym hasredir redir outlet
#   E src owner elem      owner C:<const> | F:<n> (forChild) | R:<n> (forRoot,
#                         provideRouter) | N:<nid> | O ; elem N:<nid> | S:<name>
#   L src owner           a list that exists (possibly empty)
#   I src local spec imported
#   M src Enum.Member value
# Paths in spec/lazyspec are normalised, without extension.
_UR_PARSE_AWK='
function addtok(t, v) { nt++; tt[nt] = t; tv[nt] = v }
function normpath(p,   n, a, i, out, k, o) {
  n = split(p, a, "/"); k = 0
  for (i = 1; i <= n; i++) {
    if (a[i] == "" || a[i] == ".") continue
    if (a[i] == "..") { if (k > 0) k--; continue }
    o[++k] = a[i]
  }
  out = ""
  for (i = 1; i <= k; i++) out = out (out == "" ? "" : "/") o[i]
  return out
}
function resolve(spec,   s) {
  s = spec; sub(/#.*/, "", s); sub(/\.ts$/, "", s)
  if (s ~ /^\.\.?\//) return normpath(dir "/" s)
  return normpath(s)
}
function rec(s) { gsub(/\t/, " ", s); return s }
function emitL(o) { if (!((o) in seenL)) { seenL[o] = 1; printf "L\t%s\t%s\n", src, o } }
function emitE(o, e) { emitL(o); printf "E\t%s\t%s\t%s\n", src, o, e }
function flushauth(  cur) {
  if (item == "") return
  cur = auth[autho]
  if (index(", " cur ", ", ", " item ", ") == 0) auth[autho] = (cur == "" ? item : cur ", " item)
  item = ""
}
function endcap(  sym) {
  if (capk == "loadComponent") {
    sym = capsym
    if (sym == "" || sym == "then") { sym = capstr; sub(/.*\//, "", sym) }
    if (comp[capo] == "") comp[capo] = sym
  } else if (capstr != "") {
    lazy[capo] = resolve(capstr)
    lazysym[capo] = (capsym != "" && capsym != "then") ? capsym : ""
  }
  cap = 0
}
# import a, { b, c as d } from "x"  ->  I records; returns the index of "x".
function parseimport(j,   k, spec, n, i, loc, imp) {
  k = j + 1; n = 0
  if (tt[k] == "I" && tv[k] == "type") k++
  if (tt[k] == "I" && tv[k] != "from") { n++; loc[n] = tv[k]; imp[n] = "default"; k++ }
  if (tt[k] == "P" && tv[k] == ",") k++
  if (tt[k] == "P" && tv[k] == "{") {
    k++
    while (k <= nt && !(tt[k] == "P" && tv[k] == "}")) {
      if (tt[k] == "I" && tv[k] != "type") {
        n++; imp[n] = tv[k]; loc[n] = tv[k]
        if (tt[k + 1] == "I" && tv[k + 1] == "as" && tt[k + 2] == "I") { loc[n] = tv[k + 2]; k += 2 }
      }
      k++
    }
    k++
  }
  while (k <= nt && !(tt[k] == "I" && tv[k] == "from") && !(tt[k] == "S")) k++
  if (tt[k] == "I" && tv[k] == "from") k++
  if (tt[k] != "S") return j
  spec = resolve(tv[k])
  for (i = 1; i <= n; i++) printf "I\t%s\t%s\t%s\t%s\n", src, loc[i], spec, imp[i]
  return k
}
{ src_text = src_text $0 "\n" }
END {
  s = src_text; L = length(s); i = 1; nt = 0
  while (i <= L) {
    c = substr(s, i, 1)
    if (c == "/" && substr(s, i + 1, 1) == "/") { while (i <= L && substr(s, i, 1) != "\n") i++; continue }
    if (c == "/" && substr(s, i + 1, 1) == "*") {
      j = index(substr(s, i + 2), "*/"); if (j == 0) break
      i = i + 2 + j + 1; continue
    }
    if (c == "\"" || c == "\047" || c == "`") {
      q = c; v = ""; i++
      while (i <= L) {
        d = substr(s, i, 1)
        if (d == "\\") { v = v substr(s, i + 1, 1); i += 2; continue }
        if (d == q) break
        v = v d; i++
      }
      i++; addtok("S", v); continue
    }
    if (c ~ /[A-Za-z0-9_$]/) {
      v = ""
      while (i <= L && substr(s, i, 1) ~ /[A-Za-z0-9_$]/) { v = v substr(s, i, 1); i++ }
      addtok("I", v); continue
    }
    if (index("{}[](),:.=", c) > 0) addtok("P", c)
    i++
  }

  sp = 0; nobj = 0; cap = 0; authcap = 0; fk = 0; pendc = ""; pendd = -1; awaitc = ""; awaitd = -1
  for (j = 1; j <= nt; j++) {
    t = tt[j]; v = tv[j]
    if (enumonly && !(t == "I" && (v == "enum" || v == "import"))) {
      if (t == "P" && (v == "{" || v == "[" || v == "(")) sp++
      else if (t == "P" && (v == "}" || v == "]" || v == ")")) { if (sp > 0) sp-- }
      continue
    }
    if (sp == 0 && t == "I" && v == "import" && !(tt[j + 1] == "P" && (tv[j + 1] == "(" || tv[j + 1] == "."))) {
      j = parseimport(j); continue
    }
    if (t == "I" && v == "enum" && tt[j + 1] == "I" && tt[j + 2] == "P" && tv[j + 2] == "{") {
      en = tv[j + 1]; k = j + 3
      while (k <= nt && !(tt[k] == "P" && tv[k] == "}")) {
        if (tt[k] == "I" && tt[k + 1] == "P" && tv[k + 1] == "=" && tt[k + 2] == "S") {
          printf "M\t%s\t%s.%s\t%s\n", src, en, tv[k], rec(tv[k + 2]); k += 3; continue
        }
        k++
      }
      j = k; continue
    }
    if (cap) {
      if (t == "P" && (v == "," || v == "}") && sp == capd) endcap()
      else if (t == "S" && capstr == "") capstr = v
      else if (t == "I" && j > 1 && tt[j - 1] == "P" && tv[j - 1] == ".") capsym = v
    }
    if (authcap && sp == authd) {
      if (t == "P" && (v == "," || v == "]")) { flushauth(); if (v == "]") authcap = 0 }
      else if (t == "S" || t == "I") item = item v
      else if (t == "P" && v == ".") item = item "."
    }
    if (!cap && !authcap) {
      if (t == "I" && (v == "const" || v == "let" || v == "var") && tt[j + 1] == "I") { pendc = tv[j + 1]; pendd = sp; j++; continue }
      if (t == "I" && v == "export" && tt[j + 1] == "I" && tv[j + 1] == "default") {
        if (tt[j + 2] == "P" && (tv[j + 2] == "[" || tv[j + 2] == "{")) { awaitc = "default"; awaitd = sp; emitL("C:default"); j++; continue }
        if (tt[j + 2] == "I" && tv[j + 2] != "class" && tv[j + 2] != "function" && tv[j + 2] != "async") { emitE("C:default", "S:" tv[j + 2]); j += 2; continue }
      }
      if (t == "P" && v == "=" && pendc != "" && sp == pendd) {
        awaitc = pendc; awaitd = sp; pendc = ""
        emitL("C:" awaitc)
        if (tt[j + 1] == "I" && !(tt[j + 2] == "P" && (tv[j + 2] == "(" || tv[j + 2] == "."))) { emitE("C:" awaitc, "S:" tv[j + 1]); awaitc = "" }
        continue
      }
    }
    if (t == "P" && (v == "{" || v == "[" || v == "(")) {
      okk = (sp >= 1 && st[sp] == "{") ? curkey[so[sp]] : (sp >= 1 ? sk[sp] : "")
      e = 0
      for (k = sp; k >= 1; k--) if (so[k] > 0) { e = so[k]; break }
      nl = ""
      if (awaitc != "" && sp == awaitd) { nl = "C:" awaitc; awaitc = "" }
      else if (v == "[" && sp >= 1 && st[sp] == "{" && curkey[so[sp]] == "children" && !cap && !authcap) nl = "N:" so[sp]
      else if (v == "(" && j > 1 && tt[j - 1] == "I" && (tv[j - 1] == "forRoot" || tv[j - 1] == "forChild" || tv[j - 1] == "provideRouter") && !cap) { fk++; nl = (tv[j - 1] == "forChild" ? "F:" : "R:") fk; emitL(nl) }
      else if (v == "[" && sp >= 1 && st[sp] == "(" && (substr(lk[sp], 1, 2) == "F:" || substr(lk[sp], 1, 2) == "R:") && tt[j - 1] == "P" && tv[j - 1] == "(") nl = lk[sp]
      if (nl != "") emitL(nl)
      own = ""
      if (v == "{") own = (nl != "") ? nl : ((sp >= 1 && (st[sp] == "[" || st[sp] == "(")) ? lk[sp] : "")
      sp++; st[sp] = v; sk[sp] = okk; so[sp] = 0; lk[sp] = (v == "{") ? "" : nl
      if (v == "{") { nobj++; so[sp] = nobj; oenc[nobj] = e; okey[nobj] = okk; curkey[nobj] = ""; oown[nobj] = own }
      continue
    }
    if (t == "P" && (v == "}" || v == "]" || v == ")")) { if (sp > 0) sp--; continue }
    if (cap || authcap) continue
    if (t == "I" && sp >= 1 && (st[sp] == "[" || st[sp] == "(") && lk[sp] != "") {
      spread = (tt[j - 1] == "P" && tv[j - 1] == "." && tv[j - 2] == "." && tv[j - 3] == ".")
      if ((tt[j - 1] == "P" && (tv[j - 1] == "[" || tv[j - 1] == "(" || tv[j - 1] == ",")) || spread) {
        if (!(tt[j + 1] == "P" && (tv[j + 1] == "." || tv[j + 1] == "(" || tv[j + 1] == ":"))) emitE(lk[sp], "S:" v)
      }
      continue
    }
    if (sp >= 1 && st[sp] == "{" && t == "P" && v == ",") { curkey[so[sp]] = ""; continue }
    if (sp >= 1 && st[sp] == "{" && (t == "I" || t == "S") && tt[j + 1] == "P" && tv[j + 1] == ":") {
      o = so[sp]; curkey[o] = v; n2 = tt[j + 2]; v2 = tv[j + 2]
      if (v == "path") {
        if (n2 == "S") { path[o] = v2; isr[o] = 1 }
        else if (n2 == "I") { path[o] = "{" v2 "}"; isr[o] = 1 }
      } else if (v == "component" && n2 == "I") comp[o] = v2
      else if (v == "outlet" && n2 == "S") outlet[o] = v2
      else if (v == "redirectTo" && n2 == "S") { redir[o] = v2; hasredir[o] = 1 }
      else if (v == "children" && n2 == "I") emitE("N:" o, "S:" v2)
      else if (v == "loadComponent" || v == "loadChildren") {
        cap = 1; capo = o; capk = v; capd = sp; capstr = ""; capsym = ""
      } else if (v == "authorities" && okey[o] == "data" && n2 == "P" && v2 == "[") {
        authcap = 1; autho = oenc[o]; hasauth[autho] = 1; authd = sp + 1; item = ""
      }
      j++
      continue
    }
  }

  for (o = 1; o <= nobj; o++) {
    if (!isr[o]) continue
    printf "N\t%s\t%d\t%s\t%s\t%s\t%d\t%s\t%s\t%d\t%s\t%s\n", src, o, rec(path[o]), rec(comp[o]), rec(auth[o]), hasauth[o] ? 1 : 0, lazy[o], lazysym[o], hasredir[o] ? 1 : 0, rec(redir[o]), rec(outlet[o])
    emitE(oown[o] == "" ? "O" : oown[o], "N:" o)
  }
}
'

# Stage 2: resolve names and mounts, walk from the roots and print rows
#   path  component  authorities  source
# First input: the scanned file list; second: the stage-1 records.
_UR_RESOLVE_AWK='
function jn(a, b) { if (a == "") return b; if (b == "") return a; return a "/" b }
function target(l,   f, m, best) {
  if (l == "") return ""
  if (!((l ".ts") in isfile) && l ~ /\.module$/) { m = l; sub(/\.module$/, "-routing.module", m); if ((m ".ts") in isfile) l = m }
  if ((l ".ts") in isfile) return l ".ts"
  if ((l "/index.ts") in isfile) return l "/index.ts"
  best = ""
  for (f in isfile)
    if (length(f) > length(l) + 4 && substr(f, length(f) - length(l) - 3) == "/" l ".ts" && (best == "" || f < best)) best = f
  return best
}
function lfile(L) { return substr(L, 1, index(L, "|") - 1) }
# The list a name stands for in file f, or "".
function symlist(f, name, d,   x, a, g) {
  if (d > 8) return ""
  if ((f "|C:" name) in islist) return f "|C:" name
  if ((f "|" name) in imp) {
    split(imp[f "|" name], a, SUBSEP)
    g = target(a[1])
    if (g == "") return ""
    if (a[2] == "default") return ((g "|C:default") in islist) ? g "|C:default" : ""
    return symlist(g, a[2], d + 1)
  }
  return ""
}
# The lists a loadChildren of node k mounts, joined by \001, or "".
function mounts(k,   g, out, i) {
  if (nlspec[k] == "") return ""
  g = target(nlspec[k])
  if (g == "") return ""
  if (nlsym[k] != "" && ((g "|C:" nlsym[k]) in islist)) return g "|C:" nlsym[k]
  out = ""
  for (i = 1; i <= nl; i++) if (lfile(lorder[i]) == g && (substr(lorder[i], length(g) + 2, 2) == "F:" || substr(lorder[i], length(g) + 2, 2) == "R:")) out = out (out == "" ? "" : "\001") lorder[i]
  if (out == "" && ((g "|C:default") in islist)) out = g "|C:default"
  return out
}
function authshow(a,   n, p, i, x, out) {
  if (a == "") return "-"
  n = split(a, p, ", "); out = ""
  for (i = 1; i <= n; i++) {
    x = (p[i] in enumv) ? enumv[p[i]] : p[i]
    if (index(", " out ", ", ", " x ", ") == 0) out = out (out == "" ? "" : ", ") x
  }
  return out
}
function render(L, prefix, pauth, d,   i, e, f, l2) {
  if (d > 16) return
  f = lfile(L)
  for (i = 1; i <= ne[L]; i++) {
    e = el[L, i]
    if (substr(e, 1, 2) == "N:") node(f "#" substr(e, 3), prefix, pauth, d)
    else { l2 = symlist(f, substr(e, 3), 0); if (l2 != "") render(l2, prefix, pauth, d + 1) }
  }
}
function node(k, prefix, pauth, d,   p, full, a, cl, ms, nm, parts, i, cm) {
  p = npath[k]; gsub(/^\/+|\/+$/, "", p)
  full = jn(prefix, p)
  a = nhas[k] ? nauth[k] : pauth
  cl = nfile[k] "|N:" nid[k]
  ms = mounts(k)
  cm = ncomp[k]
  if (cm == "" && nhr[k]) cm = "redirect to " (nredir[k] == "" ? "/" : nredir[k])
  if (cm == "" && nlspec[k] != "" && ms == "") { cm = nlsym[k]; if (cm == "") { cm = nlspec[k]; sub(/.*\//, "", cm) }; cm = "lazy: " cm }
  if (cm != "" || ((ne[cl] + 0) == 0 && ms == "")) {
    if (cm == "") cm = "-"
    if (nout[k] != "") cm = cm " (outlet: " nout[k] ")"
    printf "%s\t%s\t%s\t%s\n", "/" full, cm, authshow(a), nfile[k]
  }
  if ((ne[cl] + 0) > 0) render(cl, full, a, d + 1)
  if (ms != "") { nm = split(ms, parts, "\001"); for (i = 1; i <= nm; i++) render(parts[i], full, a, d + 1) }
}
FNR == NR { isfile[$0] = 1; next }
$1 == "L" { L = $2 "|" $3; if (!(L in islist)) { islist[L] = 1; nl++; lorder[nl] = L } ; next }
$1 == "E" { L = $2 "|" $3; if (!(L in islist)) { islist[L] = 1; nl++; lorder[nl] = L }; ne[L]++; el[L, ne[L]] = $4; next }
$1 == "I" { imp[$2 "|" $3] = $4 SUBSEP $5; next }
$1 == "M" { enumv[$3] = $4; next }
$1 == "U" { imported[$2] = 1; if ($2 !~ /^\./) { nu++; ulist[nu] = $2 }; next }
$1 == "N" {
  k = $2 "#" $3; nn++; norder[nn] = k; nfile[k] = $2; nid[k] = $3
  npath[k] = $4; ncomp[k] = $5; nauth[k] = $6; nhas[k] = $7 + 0; nlspec[k] = $8; nlsym[k] = $9
  nhr[k] = $10 + 0; nredir[k] = $11; nout[k] = $12; next
}
END {
  for (i = 1; i <= nl; i++) {
    L = lorder[i]
    for (j = 1; j <= ne[L]; j++) if (substr(el[L, j], 1, 2) == "S:") { l2 = symlist(lfile(L), substr(el[L, j], 3), 0); if (l2 != "") ref[l2] = 1 }
  }
  for (i = 1; i <= nn; i++) {
    k = norder[i]
    if (nlspec[k] == "") continue
    g = target(nlspec[k]); if (g != "") lazyfile[g] = 1
    ms = mounts(k); m = split(ms, parts, "\001")
    for (j = 1; j <= m; j++) ref[parts[j]] = 1
  }
  for (i = 1; i <= nl; i++) {
    L = lorder[i]; f = lfile(L); o = substr(L, length(f) + 2)
    if (f in lazyfile) continue
    b = f; sub(/\.ts$/, "", b)
    if (!(b in imported)) for (u = 1; u <= nu; u++) if (length(b) > length(ulist[u]) && substr(b, length(b) - length(ulist[u])) == "/" ulist[u]) { imported[b] = 1; break }
    if (o == "O" || substr(o, 1, 2) == "R:" || (substr(o, 1, 2) == "F:" && (b in imported)) || (substr(o, 1, 2) == "C:" && !(L in ref))) render(L, "", "", 0)
  }
}
'

# grep -H lines (file:text) -> "U\t<imported path, no extension>".
_UR_IMPORTS_AWK='
function normpath(p,   n, a, i, out, k, o) {
  n = split(p, a, "/"); k = 0
  for (i = 1; i <= n; i++) {
    if (a[i] == "" || a[i] == ".") continue
    if (a[i] == "..") { if (k > 0) k--; continue }
    o[++k] = a[i]
  }
  out = ""
  for (i = 1; i <= k; i++) out = out (out == "" ? "" : "/") o[i]
  return out
}
{
  c = index($0, ":"); f = substr($0, 1, c - 1); line = substr($0, c + 1)
  if (line ~ /^[ \t]*(\/\/|\*|\/\*)/) next
  d = f; if (d ~ /\//) sub(/\/[^\/]*$/, "", d); else d = "."
  while (match(line, /(from|import\()[ \t]*["\047][^"\047]+["\047]/)) {
    m = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
    sub(/^(from|import\()[ \t]*["\047]/, "", m); sub(/["\047]$/, "", m); sub(/\.ts$/, "", m)
    if (m ~ /^\.\.?\//) m = normpath(d "/" m); else m = normpath(m)
    print "U\t" m
  }
}
'

_ur_rows() { # <repo> <ts list> <route-file list>
  local repo="$1" all="$2" list="$3" f spec g
  while IFS= read -r f; do
    awk -v src="$f" -v dir="$(dirname "$f")" -v enumonly=0 "$_UR_PARSE_AWK" "$repo/$f"
  done <"$list" >"$_UR_TMP/raw"
  # Enums behind the authorities: the files that the names used in an
  # authority (`Authority` of `Authority.ADMIN`) are imported from.
  awk -F '\t' '
    $1 == "N" && $6 != "" { n = split($6, p, ", "); for (i = 1; i <= n; i++) if (index(p[i], ".")) { sub(/\..*/, "", p[i]); want[$2 "|" p[i]] = 1 } }
    $1 == "I" { imp[$2 "|" $3] = $4 }
    END { for (k in want) if (k in imp) print imp[k] }
  ' "$_UR_TMP/raw" | LC_ALL=C sort -u | while IFS= read -r spec; do
    g=""
    if grep -qxF "$spec.ts" "$all"; then
      g="$spec.ts"
    else
      g=$(awk -v s="/$spec.ts" 'length($0) > length(s) && substr($0, length($0) - length(s) + 1) == s { print; exit }' "$all")
    fi
    [ -z "$g" ] || grep -qxF "$g" "$list" || awk -v src="$g" -v dir="$(dirname "$g")" -v enumonly=1 "$_UR_PARSE_AWK" "$repo/$g"
  done >>"$_UR_TMP/raw"
  # U <path>: every module path some file imports (relative paths resolved,
  # `app/...` kept), comment lines skipped, so that a forChild module nothing
  # imports is known to be dead.
  (cd "$repo" && tr '\n' '\0' <"$all" | xargs -0 grep -HE "(from|import\()[[:space:]]*['\"][^'\"]+['\"]" 2>/dev/null || true) |
    awk "$_UR_IMPORTS_AWK" | LC_ALL=C sort -u >>"$_UR_TMP/raw"
  cat "$_UR_TMP/raw"
}

_ur_render() { # <repo> <sorted rows file>
  local name
  name=$(basename "$1")
  printf '# UI Routes — %s\n\n' "$name"
  printf '%s\n' "Built by \`prescan-ui-routes.sh\` from this repo's Angular route files, with no model call, on every prescan. It lists the pages the code declares and the authorities each needs; routes built at run time are not listed. Use it to learn that a page exists, and the navigation hints to learn how to reach it by clicks."
  printf '\n## Routes\n\n| Path | Component | Authorities | Source |\n|------|-----------|-------------|--------|\n'
  awk -F '\t' '{ for (i = 1; i <= NF; i++) gsub(/\|/, "/", $i); printf "| %s | %s | %s | %s |\n", $1, $2, $3, $4 }' "$2"
}

main() {
  local repo="" out="" have_out=false
  while [ $# -gt 0 ]; do
    case "$1" in
    --repo)
      [ $# -ge 2 ] || _ur_usage
      repo="$2"
      shift 2
      ;;
    --out)
      [ $# -ge 2 ] || _ur_usage
      out="$2"
      have_out=true
      shift 2
      ;;
    --help | -h) _ur_usage ;;
    *) _ur_usage ;;
    esac
  done
  [ -n "$repo" ] || _ur_usage
  if [ "$have_out" = true ] && [ -z "$out" ]; then _ur_usage; fi
  [ -d "$repo" ] || {
    echo "prescan-ui-routes: repo not found: $repo" >&2
    exit 2
  }
  repo=$(cd "$repo" && pwd -P)

  local tmp status=none framework=none count=0 nfiles=0
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/ui-routes.XXXXXX")
  _UR_TMP="$tmp"
  trap '_ur_cleanup' EXIT

  _ur_ts_files "$repo" >"$tmp/ts"
  _ur_route_files "$repo" "$tmp/ts" >"$tmp/files"
  nfiles=$(grep -c . "$tmp/files" || true)
  if [ "$nfiles" -gt 0 ]; then
    framework=angular
    _ur_rows "$repo" "$tmp/ts" "$tmp/files" >"$tmp/records"
    awk -F '\t' "$_UR_RESOLVE_AWK" "$tmp/files" "$tmp/records" | LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k4,4 -k2,2 -k3,3 | uniq >"$tmp/rows"
    count=$(grep -c . "$tmp/rows" || true)
    [ "$count" -eq 0 ] || status=written
  else
    framework=$(_ur_other_framework "$repo")
    if [ -n "$framework" ]; then status=unsupported; else framework=none; fi
  fi

  if [ "$have_out" = false ]; then
    [ "$status" != written ] || _ur_render "$repo" "$tmp/rows"
    return 0
  fi
  if [ "$status" = written ]; then
    mkdir -p "$(dirname "$out")"
    _ur_render "$repo" "$tmp/rows" >"$tmp/map.md"
    if [ -f "$out" ] && cmp -s "$tmp/map.md" "$out"; then :; else mv "$tmp/map.md" "$out"; fi
  else
    rm -f "$out"
  fi
  echo "UI_ROUTES_STATUS=$status"
  echo "UI_ROUTES_FRAMEWORK=$framework"
  echo "UI_ROUTES_COUNT=$count"
  echo "UI_ROUTES_FILES=$nfiles"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
