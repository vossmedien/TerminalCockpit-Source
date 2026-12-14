extension ClaudeWorkerRemovalGuard {
    /// A small shell lexer: quotes, escapes, `$…`, separators, redirections; it judges each simple command.
    /// Recursive targets are checked twice: as text, and physically (`cd -P` on the deepest existing
    /// directory), so a symlink in the worktree cannot lead a recursive `rm`, `find -delete` or `git clean`
    /// out of it (review 23.11.2026). No `'` in here: the script hands it to awk single-quoted.
    static let lexer = ##"""
    function base(w,   n, p) { n = split(w, p, "/"); return p[n] }
    function norm(p,   n, q, i, out, k, st) {
      if (p == "/tmp" || index(p, "/tmp/") == 1 || p == "/var" || index(p, "/var/") == 1) p = "/private" p
      n = split(p, q, "/"); k = 0
      for (i = 1; i <= n; i++) {
        if (q[i] == "" || q[i] == ".") continue
        if (q[i] == "..") { if (k > 0) k--; continue }
        st[++k] = q[i]
      }
      out = ""
      for (i = 1; i <= k; i++) out = out "/" st[i]
      return out == "" ? "/" : out
    }
    function within(p, b) { return b != "" && (p == b || index(p, b "/") == 1) }
    function flag(c) { if (code == "" || c != "outside") code = c }
    # Single quotes close and reopen around a double-quoted one, no backslash: BWK awk keeps a doubled one.
    function sq(s) { gsub(/\047/, "\047\"\047\"\047", s); return "\047" s "\047" }
    # The physical path of an absolute directory text: its deepest existing part via `cd -P`, the rest as text.
    # A path with a line break gives "", so it counts as outside; 64 lookups at most stay inside the 5 s.
    function phys(d,   cmd, r) {
      if (d in PC) return PC[d]
      if (++lookups > 64) { flag("long"); return "" }
      cmd = "p=" sq(d) "; t=; until cd -P -- \"$p\" 2>/dev/null; do t=/${p##*/}$t; p=${p%/*}; "
      cmd = cmd "[ -n \"$p\" ] || p=/; done; r=$(pwd -P; printf x); r=${r%x}; r=${r%?}$t; "
      cmd = cmd "case $r in *\"\n\"*) ;; *) printf %s\\\\n \"$r\" ;; esac"
      r = ""
      if ((cmd | getline r) <= 0) r = ""
      close(cmd)
      PC[d] = r
      return r
    }
    function bases() {
      if (based) return
      based = 1; proot = norm(phys(root)); pscratch = scratch == "" ? "" : norm(phys(scratch))
    }
    # Where the target lands physically; a glob before a later `/` may cross any symlink, so it never passes.
    function physin(raw, glob, self,   d, b, ph) {
      if (glob && raw ~ /[*?[][^\/]*\//) return 0
      if (raw ~ /\/$/ || raw ~ /(^|\/)\.\.?$/) ph = phys(raw)
      else {
        d = raw; sub(/\/[^\/]*$/, "", d); b = substr(raw, length(d) + 2)
        ph = phys(d == "" ? "/" : d) "/" b
      }
      ph = norm(ph); bases()
      return within(ph, pscratch) || (within(ph, proot) && (self || ph != proot))
    }
    # Text run again later: a recursive rm, an rm with `$`, or a command name from a variable with a
    # recursive flag, also behind quotes or backslashes (`r\\m`, `$x -rf`).
    function inline(t) {
      gsub(/[\\\042\047]|\$\(\)|\[|\]/, "", t)
      return t ~ inl || (t ~ rmq && index(t, "$") > 0) || (t ~ dynq && t ~ /rm/)
    }
    function word() {
      if (wbrace && buf ~ /,|\.\./) wexp = 1
      if (buf != "" || wexp || wq || whome) {
        if (wq && inline(buf)) flag("inline")
        if (wq && buf ~ killq && index(buf, "$") > 0) flag("kill")
        if (skip) skip = 0
        else { nw++; W[nw] = buf; E[nw] = wexp; H[nw] = whome; G[nw] = wglob }
      }
      buf = ""; wexp = 0; wq = 0; whome = 0; wglob = 0; wbrace = 0
    }
    # `self`: the worktree itself may be the target (`find . -name x -delete`), never for rm.
    function target(j, self,   p, rest, first, raw) {
      if (E[j]) { flag("variable"); return }
      if (H[j] || (G[j] && W[j] ~ /(^|\/)\.[^\/]*[*?[]/)) { flag("outside"); return }
      raw = W[j]
      if (raw !~ /^\// && !cwdok && root != "") { flag("outside"); return }
      if (raw !~ /^\//) raw = rcwd "/" raw
      p = norm(raw)
      if (root == "") return
      if (!within(p, scratch)) {
        if ((p == root && !self) || !within(p, root)) { flag("outside"); return }
        rest = substr(p, length(root) + 2); first = rest
        if (index(rest, "/") > 0) first = substr(rest, 1, index(rest, "/") - 1)
        if (G[j] && first ~ /[*?[]/) { flag("outside"); return }
      }
      if (!physin(raw, G[j], self)) flag("outside")
    }
    # `onlyrec`: an `rm` word behind another command (`watch rm -rf …`) counts only when recursive.
    function remove(k, dyn, onlyrec,   j, w, rec) {
      rec = 0
      for (j = k + 1; j <= nw; j++) {
        w = W[j]
        if (E[j] || w !~ /^-./) break
        if (w == "--") { j++; break }
        if ((w ~ /^--r/ && index("--recursive", w) == 1) || w ~ /^-[A-Za-z]*[rR]/) rec = 1
      }
      if (onlyrec && !rec) return
      if (rec) sawrec = 1
      if (dyn) { flag("variable"); return }
      for (; j <= nw; j++) {
        if (E[j]) { flag("variable"); return }
        if (rec) target(j, 0)
      }
    }
    # `find … -delete`: every start point (none means `.`) like a recursive rm target.
    function finddel(k,   j, del, start, follow) {
      del = 0; follow = 0
      for (j = k + 1; j <= nw; j++) {
        if (W[j] == "-delete") del = 1
        if (W[j] == "-follow" || W[j] ~ /^-[PEXsxd]*[HL][HLPEXsxd]*$/) follow = 1
      }
      if (!del) return
      sawrec = 1; start = 0
      # `-H`/`-L`/`-follow` follow a linked start point out of the worktree.
      if (follow) { flag("outside"); return }
      for (j = k + 1; j <= nw; j++) {
        if (!E[j] && (W[j] ~ /^-[HLPEXsxd]+$/ || W[j] == "--")) continue
        if (!E[j] && W[j] == "-f") { if (++j <= nw) { start++; target(j, 1) } continue }
        if (!E[j] && W[j] ~ /^[-(!]/) break
        start++; target(j, 1)
      }
      if (!start) { nw++; W[nw] = "."; E[nw] = H[nw] = G[nw] = 0; target(nw, 1) }
    }
    # `git clean` cleans the repository of its directory (`-C`), which must lie in the worktree or scratchpad.
    function gitclean(k,   j, raw, known, p, alias) {
      raw = rcwd; known = cwdok; alias = gitcfg
      for (j = k + 1; j <= nw; j++) {
        if (W[j] == "-C" && j < nw) {
          j++
          if (E[j]) { flag("variable"); return }
          if (H[j]) { flag("outside"); return }
          if (W[j] ~ /^\//) { raw = W[j]; known = 1 } else raw = raw "/" W[j]
          continue
        }
        if (W[j] == "-c") { if (++j <= nw && tolower(W[j]) ~ /^alias\.[^=]*=.*clean/) alias = 1; continue }
        if (W[j] ~ /^--(git-dir|work-tree|namespace)/) gitenv = 1
        if (W[j] !~ /^-/) break
      }
      # An alias given here (`-c`, `GIT_CONFIG_*`) may be `clean`; one from the git config is not read.
      if (j > nw || (W[j] != "clean" && !alias)) return
      for (j++; j <= nw; j++) if (W[j] == "--dry-run" || W[j] ~ /^-[A-Za-z]*n[A-Za-z]*$/) return
      sawrec = 1
      if (gitenv || gitany || (!known && root != "")) { flag("outside"); return }
      if (root == "") return
      p = norm(raw)
      if (!within(p, root) && !within(p, scratch)) { flag("outside"); return }
      bases(); p = norm(phys(raw))
      if (!within(p, proot) && !within(p, pscratch)) flag("outside")
    }
    function stop(k,   j) { for (j = k + 1; j <= nw; j++) if (E[j]) { flag("kill"); return } }
    # A literal `cd`/`pushd` moves the directory only before a top-level `&&`; otherwise it becomes unknown.
    function chdir(k, b,   p) {
      p = W[k + 1]
      if (sep != "&&" || depth > 0) { cwdok = 0; return }
      if (b == "popd" || k >= nw || E[k + 1] || H[k + 1] || p ~ /^-/) { cwdok = 0; return }
      if (p !~ /^\// && (!cwdok || cdpath)) { cwdok = 0; return }
      rcwd = p ~ /^\// ? p : rcwd "/" p; cwd = norm(rcwd); cwdok = 1
    }
    # `eval`, `ssh host …` and `sh -c` run their words as a command again.
    function nested(k,   j, all) {
      all = ""
      for (j = k + 1; j <= nw; j++) all = all " " W[j]
      if (inline(all)) flag("inline")
      if (all ~ killq && index(all, "$") > 0) flag("kill")
    }
    function command(   i, j, k, b, dyn) {
      word(); skip = 0; gitenv = 0
      # `export GIT_WORK_TREE=…` or `CDPATH=…` earlier in the command still counts later on.
      for (i = 1; i <= nw; i++) {
        if (W[i] ~ /^GIT_(DIR|WORK_TREE)=/) gitany = 1
        if (W[i] ~ /^GIT_CONFIG_[A-Z0-9_]*=/) gitcfg = 1
        if (W[i] ~ /^CDPATH=/) cdpath = 1
      }
      for (i = 1; i < nw; i++)
        if (W[i] ~ /^-(exec|execdir|ok|okdir)$/ && base(W[i + 1]) == "rm") remove(i + 1, 1, 0)
      k = 1; dyn = 0
      while (k <= nw) {
        b = base(W[k])
        if (W[k] ~ /^GIT_(DIR|WORK_TREE)=/) gitenv = 1
        if (W[k] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || W[k] ~ /^(!|if|then|else|elif|do|while|until)$/) { k++; continue }
        if (b ~ /^(sudo|doas|nohup|command|builtin|exec|time|env|nice|timeout|caffeinate|arch|xargs)$/) {
          if (b == "xargs") dyn = 1
          for (k++; k <= nw && (W[k] ~ /^-/ || W[k] ~ /^[0-9][0-9.]*[smhd]?$/); k++)
            if (W[k] ~ /^-[ugCIJLnPsREd]$/) k++
          continue
        }
        break
      }
      if (k <= nw && b == "rm") remove(k, dyn, 0)
      if (k <= nw && b == "kill") stop(k)
      if (k <= nw && b ~ /^(cd|pushd|popd)$/) chdir(k, b)
      if (k <= nw && b ~ /^(eval|ssh|sh|bash|zsh|dash|ksh)$/) nested(k)
      if (k <= nw && b == "find") finddel(k)
      if (k <= nw && b == "git") gitclean(k)
      if (k <= nw && b == "ln") sawln = 1
      # A command name from a variable or a glob with a recursive flag (`$x -rf /`, `r[m] -rf /`) is not read.
      if (k <= nw && (E[k] || (G[k] && b ~ /[*?[]/)))
        for (j = k + 1; j <= nw; j++) if (W[j] ~ /^-[A-Za-z]*[rR][A-Za-z]*$/ || W[j] ~ /^--r/) flag("variable")
      if (k <= nw && !E[k] && b !~ /^(rm|git|eval|ssh|sh|bash|zsh|dash|ksh)$/)
        for (j = k + 1; j <= nw; j++) if (!E[j] && base(W[j]) == "rm") remove(j, 0, 1)
      nw = 0; split("", W); split("", E); split("", H); split("", G)
    }
    { text = text $0 "\n" }
    END {
      cwd = ENVIRON["RM_GUARD_CWD"]; root = ENVIRON["RM_GUARD_ROOT"]; scratch = ENVIRON["RM_GUARD_SCRATCH"]
      if (root != "") root = norm(root)
      if (scratch != "") scratch = norm(scratch)
      if (cwd == "") cwd = root
      rcwd = cwd; cwdok = cwd != ""; cdpath = ENVIRON["CDPATH"] != ""
      inl = "(^|[;&|(`\"\047[:space:]])\\\\?([^[:space:];&|]*/)?rm[[:space:]]+(-[^[:space:]]*[[:space:]]+)*"
      inl = inl "(-[A-Za-z]*[rR]|--recursive)"
      rmq = "(^|[;&|(`\"\047[:space:]])\\\\?([^[:space:];&|]*/)?rm[[:space:]]"
      dynq = "(\\$[{]?[A-Za-z_][A-Za-z0-9_]*[}]?|\\$\\([^)]*\\))[[:space:]]+(-[^[:space:]]*[[:space:]]+)*"
      dynq = dynq "(-[A-Za-z]*[rR]|--r)"
      killq = "(^|[;&|(`\"\047[:space:]])\\\\?([^[:space:];&|]*/)?kill[[:space:]]"
      s = text; n = length(s); i = 1; state = 0
      while (i <= n) {
        c = substr(s, i, 1); d = substr(s, i + 1, 1)
        if (state == 1) { if (c == "\047") state = 0; else buf = buf c; i++; continue }
        if (state == 2) {
          if (c == "\\" && d ~ /[$`"\\]/) { buf = buf d; i += 2; continue }
          if (c == "\"") { state = 0; i++; continue }
          if (c == "$" || c == "`") wexp = 1
          buf = buf c; i++; continue
        }
        if (c == "\\") { if (d != "\n") buf = buf d; i += 2; continue }
        if (c == "\047") { state = 1; wq = 1; i++; continue }
        if (c == "\"") { state = 2; wq = 1; i++; continue }
        if (c == " " || c == "\t") { word(); i++; continue }
        if (c == "#" && buf == "" && !wq && !wexp) { while (i <= n && substr(s, i, 1) != "\n") i++; continue }
        if (c == ">" || c == "<") {
          if (buf ~ /^[0-9]*$/ && !wq && !wexp) buf = ""
          word(); for (i++; i <= n && substr(s, i, 1) ~ /[<>&|]/; i++) ; skip = 1; continue
        }
        if (c == "$" && d == "(") { wexp = 1; word(); sep = "$("; command(); depth++; i += 2; continue }
        if (c == "$" && d == "{") {
          wexp = 1; j = index(substr(s, i), "}")
          if (j == 0) j = n - i + 1
          buf = buf substr(s, i, j); i += j; continue
        }
        if (c == "$") { wexp = 1; buf = buf c; i++; continue }
        if (c == "`") { wexp = 1; word(); sep = c; command(); tick = !tick; depth += tick ? 1 : -1; i++; continue }
        bopen = c == "{" && buf == "" && !wq && d ~ /[[:space:]]/
        bclose = c == "}" && buf == "" && !wq && (d == "" || d ~ /[[:space:];&|)]/)
        if (c ~ /[;&|()\n]/ || bopen || bclose) {
          word(); sep = c d; command(); i++
          if (c == "(") depth++
          if (c == ")" && depth > 0) depth--
          continue
        }
        if (c == "~" && buf == "" && !wq) whome = 1
        if (c ~ /[*?[{]/) wglob = 1
        if (c == "{" && !wq) wbrace = 1
        buf = buf c; i++
      }
      sep = ""; command()
      # A link made in the same command is not there yet when the guard looks (`ln -s / l; rm -rf l/`).
      if (sawln && sawrec) flag("outside")
      print code
    }
    """##
}
