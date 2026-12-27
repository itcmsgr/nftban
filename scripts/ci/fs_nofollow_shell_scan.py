#!/usr/bin/env python3
# =============================================================================
# NFTBan v1.241 - FS-NOFOLLOW-001 shell write-site scan
# =============================================================================
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: Copyright (c) 2024-2026 Antonios Voulvoulis <contact@nftban.com>
# meta:name="fs_nofollow_shell_scan"
# meta:type="ci"
# meta:version="1.0.0"
# meta:owner="Antonios Voulvoulis <contact@nftban.com>"
# meta:created_date="2026-12-22"
# meta:description="FS-NOFOLLOW-001 shell engine (the v1.241 writer-inventory resolver). Finds every shell write site in product code (redirections, exec fd, tee, touch, cp/mv/install/ln destination, sed -i, chown/chmod including find -exec and --reference, setfacl, flock, truncate, dd of=, nftban_atomic_write/append) with quote/arith/[[ ]]/heredoc-aware lexing, and resolves the target path across files: balanced ${...} with defaults, dirname/basename forms, same-function > file > repo-global definitions, function positional arguments at every call site in every file (\"$@\" forwarding included), $(func) echo results, mktemp dir/template, for-loop lists. Directories come from build/fhs-spec.yaml: a directory whose owner is not root or whose mode is group/world-writable is NFTBAN-controlled. Output TSV: R (resolved into an NFTBAN-controlled directory) file line kind target dir via code | O (resolved elsewhere) | U (unresolved) file line kind expr reason prefix via code. Read-only; invoked by check-artifact-class-authority.sh --fs-nofollow."
# meta:inventory.files="build/fhs-spec.yaml"
# meta:inventory.binaries="python3"
# meta:inventory.env_vars=""
# meta:inventory.config_files=""
# meta:inventory.systemd_units=""
# meta:inventory.network=""
# meta:inventory.privileges="none"
# =============================================================================
# Usage: fs_nofollow_shell_scan.py REPO_ROOT
import os,re,sys,shlex,collections
os.chdir(sys.argv[1] if len(sys.argv)>1 else ".")
def _spec_dirs(spec="build/fhs-spec.yaml"):
    """(nftban-controlled, root-only) directory sets from the directories: section."""
    nd,rd=set(),set(); cur=None; insec=False
    def close(c):
        if not c: return
        md=int(c.get("mode","0755"),8)
        (nd if c.get("owner","root")!="root" or md & 0o022 else rd).add(c["path"])
    for l in open(spec,encoding="utf-8"):
        if l.startswith("directories:"): insec=True; continue
        if insec and re.match(r'^[a-z_]+:',l): break
        if not insec: continue
        m=re.match(r'^    - path:\s*(\S+)',l)
        if m: close(cur); cur={"path":m.group(1)}; continue
        m=re.match(r'^      (owner|mode):\s*"?([^"\s]+)"?',l)
        if cur and m: cur[m.group(1)]=m.group(2)
    close(cur)
    if not nd: sys.exit("fs scan: zero NFTBAN-controlled directories parsed from %s"%spec)
    return nd,rd
NDIRS,_RD=_spec_dirs()
# node_exporter textfile collector: not in the spec; group-writable by the exporter account.
NDIRS|={"/var/lib/node_exporter","/var/lib/node_exporter/textfile_collector"}
RDIRS=_RD|set("/run/nftban-writers /run/nftban-firewall-validate /var/log /var/lib /run /var/cache /etc /tmp /var/tmp /usr /opt /root /home /var/spool /var/www /srv /boot /lib /bin /sbin".split())
G={"NFTBAN_LOG_DIR":"/var/log/nftban","NFTBAN_CACHE_DIR":"/var/cache/nftban","NFTBAN_DATA_DIR":"/var/lib/nftban","NFTBAN_RUN_DIR":"/run/nftban","NFTBAN_STATE_DIR":"/var/lib/nftban/state","NFTBAN_LIB_DIR":"/usr/lib/nftban","NFTBAN_CONFIG_DIR":"/etc/nftban","NFTBAN_CONF_DIR":"/etc/nftban","NFTBAN_WRITERS_DIR":"/run/nftban-writers","HOME":"/root","TMPDIR":"/tmp"}
def dclass(path):
    path=path.split("*")[0].rstrip("/")
    par=os.path.dirname(path)
    best=None
    for d in NDIRS|RDIRS:
        if par==d or par.startswith(d+"/"):
            if best is None or len(d)>len(best): best=d
    if best is None: return None,None
    return best,("NFTBAN" if best in NDIRS else "ROOT")
FUNC=re.compile(r'^\s*(?:function\s+)?([A-Za-z_][\w:.-]*)\s*\(\)\s*\{?\s*(?:#.*)?$|^\s*function\s+([A-Za-z_][\w:.-]*)\s*\{?\s*$|^\s*(?:function\s+)?([A-Za-z_][\w:.-]*)\s*\(\)\s*\{')
SKIPDIR=("./docs","./scripts/ci","./scripts/lab","./tools","./.github","./website","./wiki","./build","./vendor")
# ---------------------------------------------------------------- lexing
QSTATE=[None]
def mask(line,carry=False):
    """per-char flag: True where the char is shell syntax (not inside quotes, (( )), [[ ]], $(( )), comments)."""
    n=len(line); m=[True]*n; i=0; q=QSTATE[0] if carry else None; arith=0; dbr=0
    while i<n:
        c=line[i]
        if q=="'":
            m[i]=False
            if c=="'": q=None
            i+=1; continue
        if q=='"':
            m[i]=False
            if c=="\\":
                if i+1<n: m[i+1]=False
                i+=2; continue
            if c=='"': q=None
            i+=1; continue
        if c=="#" and (i==0 or line[i-1] in " \t;"):
            for k in range(i,n): m[k]=False
            break
        if c in "'\"": q=c; m[i]=False; i+=1; continue
        if line.startswith("$((",i) or line.startswith("((",i): arith+=1; m[i]=m[i+1]=False; i+=2+(1 if c=="$" else 0); continue
        if arith and line.startswith("))",i): arith-=1; m[i]=m[i+1]=False; i+=2; continue
        if line.startswith("[[",i): dbr+=1; i+=2; continue
        if dbr and line.startswith("]]",i): dbr-=1; i+=2; continue
        if arith or dbr: m[i]=False
        i+=1
    if carry: QSTATE[0]=q
    return m
def word(line,i):
    """shell word starting at i (after spaces)"""
    n=len(line)
    while i<n and line[i] in " \t": i+=1
    j=i; q=None; depth=0
    while j<n:
        c=line[j]
        if q:
            if c=="\\" and q=='"': j+=2; continue
            if c==q: q=None
            j+=1; continue
        if c in "'\"": q=c; j+=1; continue
        if line.startswith("$(",j) or line.startswith("${",j): depth+=1; j+=2; continue
        if depth and c in ")}": depth-=1; j+=1; continue
        if depth: j+=1; continue
        if c in " \t;|&<>)": break
        j+=1
    return line[i:j],j
REDIR=re.compile(r'(?:(?<=[\s;&|(){}])|^)(?:[0-9]+|&)?(>>|>\|?|<>)(?!&|\()')
EXECFD=re.compile(r'\bexec\s+(?:\{\w+\}|[0-9]+)\s*(?:[<]?>>?|<>)')
CMDS=[("tee","tee"),("touch","touch"),("cp","cp/mv/install/ln dest"),("mv","cp/mv/install/ln dest"),("install","cp/mv/install/ln dest"),("ln","cp/mv/install/ln dest"),("sed","sed -i"),("chown","chown (follows)"),("chmod","chmod (follows)"),("setfacl","setfacl (follows)"),("flock","flock (O_CREAT)"),("truncate","truncate"),("dd","dd of="),("nftban_atomic_write","nftban_atomic_write"),("nftban_atomic_append","nftban_atomic_append")]
CMDRX=re.compile(r'(?:(?<=[\s;&|(`{!])|^)(tee|touch|cp|mv|install|ln|sed|chown|chmod|setfacl|flock|truncate|dd|nftban_atomic_write|nftban_atomic_append)(?=\s)')
def split_cmd(line,start,m):
    """words of the simple command beginning at start, until an unmasked ; | & or ) """
    words=[]; i=start; n=len(line)
    while i<n:
        while i<n and line[i] in " \t": i+=1
        if i>=n: break
        if m[i] and line[i] in ";|&)": break
        if m[i] and (line[i] in "<>" or (line[i].isdigit() and re.match(r'[0-9]+[<>]',line[i:]))):
            # skip redirect + its target
            while i<n and line[i] in "<>&0123456789|": i+=1
            w,i=word(line,i); continue
        w,j=word(line,i)
        if j==i: i+=1; continue
        words.append(w); i=j
    return words
def write_sites(line,m=None):
    """yield (kind, target-expr)"""
    if m is None: m=mask(line)
    for r in REDIR.finditer(line):
        if not m[r.start(1)]: continue
        # here-string / process subst / comparisons excluded above; heredoc handled by caller
        w,_=word(line,r.end())
        if not w or w.startswith(("&","(")): continue
        yield ("redirect >>" if r.group(1)==">>" else ("redirect <>" if r.group(1)=="<>" else "redirect >"),w)
    for r in EXECFD.finditer(line):
        if not m[r.start()]: continue
        w,_=word(line,r.end());
        if w: yield ("exec-fd",w)
    for r in CMDRX.finditer(line):
        if not m[r.start()]: continue
        cmd=r.group(1); kind=dict(CMDS)[cmd]
        words=split_cmd(line,r.end(),m)
        OPTVAL={"install":"ogmtS","cp":"t","mv":"tS","ln":"t","touch":"dtr","sed":"ef","flock":"wEc","truncate":"sr","chown":"","chmod":"","tee":"","setfacl":"mxMX"}
        args=[]; opts=[]; pos=[]; k=0
        while k<len(words):
            w=words[k]
            if w.startswith("-") and w!="-":
                opts.append(w)
                if len(w)==2 and w[1] in OPTVAL.get(cmd,""):
                    if w=="-t" and k+1<len(words): args.append("-t"); args.append(words[k+1])
                    k+=2; continue
            else: pos.append(w)
            args.append(w); k+=1
        if cmd=="sed":
            if not any(o.startswith("-i") or o=="--in-place" for o in opts): continue
            # last positional = file(s)
            if len(pos)>=2:
                for w in pos[1:]: yield (kind,w)
            continue
        if cmd in ("chown","chmod"):
            if cmd=="chown" and "-h" in opts: continue
            # --reference=FILE takes the place of the owner or the mode (v1.242)
            ref=[o for o in opts if o.startswith("--reference")]
            tg=pos[1:] if not ref or "--reference" in ref else pos
            for w in tg:
                if w=="{}":
                    fm=re.search(r'\bfind\s+("[^"]+"|\S+)',line[:r.start()])
                    if fm: yield ("find -exec "+cmd, fm.group(1).rstrip("/")+"/<found>")
                    continue
                if w in ("+",";","\\;"): continue
                yield (kind,w)
            continue
        if cmd=="setfacl":
            for w in pos: yield (kind,w)
            continue
        if cmd=="dd":
            for w in args:
                if w.startswith("of="): yield (kind,w[3:])
            continue
        if cmd=="flock":
            if pos and not re.match(r'^[0-9]+$',pos[0]): yield (kind,pos[0])
            continue
        if cmd=="tee":
            for w in pos: yield (kind,w)
            continue
        if cmd=="touch" or cmd=="truncate":
            for w in pos: yield (kind,w)
            continue
        if cmd in ("nftban_atomic_write","nftban_atomic_append"):
            if pos: yield (kind,pos[0])
            continue
        # cp/mv/install/ln: destination = last positional (or -t DIR)
        if cmd=="install" and "-d" in opts:
            for w in pos: yield ("install -d",w)
            continue
        tdir=None
        for k,w in enumerate(args):
            if w=="-t" and k+1<len(args): tdir=args[k+1]
            if w.startswith("--target-directory="): tdir=w.split("=",1)[1]
        if tdir: yield (kind,tdir+"/<name>")
        elif len(pos)>=2: yield (kind,pos[-1])
# ---------------------------------------------------------------- repo scan
files={}
for dp,dn,fn in os.walk("."):
    dn.sort()   # fixed order: the findings are compared with a baseline
    if "/.git" in dp or "/tests" in dp or "/testdata" in dp or "/fixtures" in dp or dp.startswith(SKIPDIR): continue
    for f in sorted(fn):
        p=os.path.join(dp,f)
        if f.endswith((".go",".md",".yaml",".yml",".json",".tsv",".txt",".conf",".service",".timer",".rules",".py",".nft",".tmpl",".j2",".html",".css",".js")): continue
        try:
            with open(p,"rb") as fh: head=fh.read(120)
        except Exception: continue
        first=head.split(b"\n")[0]
        if not(f.endswith(".sh") or (head.startswith(b"#!") and (b"sh" in first)) or f in ("postinst","preinst","prerm","postrm")): continue
        files[p[2:]]=open(p,errors="replace").read().splitlines()
# v1.242: the shell text of unit files (ExecStart=, ExecStartPre=, ...), at its own line number.
for dp,dn,fn in os.walk("./install/systemd"):
    dn.sort()
    for f in sorted(fn):
        if not f.endswith(".service"): continue
        out=[]
        for l in open(os.path.join(dp,f),errors="replace").read().splitlines():
            mu=re.match(r'^Exec[A-Za-z]+=[-+!@:]*(.*)$',l)
            mc=mu and re.search(r"\s-[a-z]*c\s+(['\"])(.*)\1\s*$",mu.group(1))
            out.append((mc.group(2) if mc else mu.group(1)) if mu else "")
        files[os.path.join(dp,f)[2:]]=out
HEREDOC=re.compile(r'<<-?\s*([\'"]?)([A-Za-z_][\w]*)\1')
ASSIGN=re.compile(r'(?:^|[\s;(])(?:local\s+|readonly\s+|export\s+|declare\s+(?:-\w+\s+)*|typeset\s+(?:-\w+\s+)*)?([A-Za-z_][A-Za-z0-9_]*)=(?=[^=])')
FORL=re.compile(r'\bfor\s+([A-Za-z_]\w*)\s+in\s+(.*?)\s*(?:;\s*do\b|$)')
READV=re.compile(r'\bread\s+(?:-[a-zA-Z]+\s+(?:\S+\s+)?)*((?:[A-Za-z_]\w*\s*)+)')
FBODY=collections.defaultdict(list); LIVE={}; MASKS={}; FV={}; FFUNC={}; FPOS=collections.defaultdict(dict); GV=collections.defaultdict(set); FUNCS=collections.defaultdict(list)
LOOPV={}; READVARS=collections.defaultdict(set)
for p,lines in files.items():
    V=collections.defaultdict(list); fmap=[]; cur=None; live=[]; hd=None; QSTATE[0]=None; masks=[]
    for i,l in enumerate(lines,1):
        if hd:
            fmap.append(cur); live.append(False); masks.append(None)
            if l.strip()==hd: hd=None
            continue
        startq=QSTATE[0]
        mk=mask(l,carry=True)
        masks.append(mk)
        if startq is not None:
            fmap.append(cur); live.append(False); continue
        mm=FUNC.match(l)
        if mm:
            nm=mm.group(1) or mm.group(2) or mm.group(3)
            FUNCS[nm].append((p,i))
            if not re.search(r'\{.*\}\s*(?:#.*)?$',l): cur=nm
        fmap.append(cur); live.append(True)
        h=[x for x in HEREDOC.finditer(l) if mk[x.start()]]
        if h: hd=h[-1].group(2)
        if l.strip().startswith("#"): continue
        for a in ASSIGN.finditer(l):
            if not mk[a.start(1)]: continue
            w,_=word(l,a.end())
            n=a.group(1)
            V[n].append((i,cur,w)); GV[n].add(w)
            mp=re.match(r'^"?\$\{?([0-9])(?:(:?[-=])([^}"]*))?\}?"?$',w)
            if mp and cur: FPOS[cur][n]=(int(mp.group(1)),mp.group(3))
        for a in re.finditer(r':\s+"?\$\{([A-Za-z_]\w*):?=',l):
            # : "${X:=default}"
            w,_=word(l,a.start()+1)
            V[a.group(1)].append((i,cur,w)); GV[a.group(1)].add(w)
        for a in FORL.finditer(l): LOOPV[(p,a.group(1))]=a.group(2)
        for a in READV.finditer(l):
            for n in a.group(1).split(): READVARS[p].add(n)
    FV[p]=V; FFUNC[p]=fmap; LIVE[p]=live; MASKS[p]=masks
    for i,l in enumerate(lines,1):
        f=fmap[i-1]
        if not f or not live[i-1]: continue
        mo=re.match(r"""^\s*(?:echo(?:\s+-[neE]+)?|printf\s+['"]%s\\n['"])\s+(\S+)\s*(?:;\s*(?:return|$).*)?$""",l)
        if mo and "$" in mo.group(1) or (mo and mo.group(1).startswith(('"/',"/"))): FBODY[f].append((p,i,mo.group(1)))
# ---------------------------------------------------------------- expansion
class U(Exception): pass
def strip_quotes(w):
    out=[];q=None;i=0
    while i<len(w):
        c=w[i]
        if q=="'":
            if c=="'": q=None
            else: out.append(c)
        elif c=="'" and q is None: q="'"
        elif c=='"': q=None if q=='"' else '"'
        elif c=="\\" and i+1<len(w): out.append(w[i+1]); i+=1
        else: out.append(c)
        i+=1
    return "".join(out)
def defs_for(p,func,name,line):
    d=FV[p].get(name,[])
    same=[x for x in d if x[1]==func and x[0]<=line and func]
    if same: return [same[-1][2]]
    top=[x for x in d if x[1] is None]
    if top: return [top[0][2]]
    if d: return list(dict.fromkeys(x[2] for x in d))[:4]
    return None
# The safe writers, by the file that implements them (v1.242: the log functions of lib/log_append.sh).
SAFE_WRITER_FNS={"cli/lib/nftban/core/nftban_file_ops.sh":("nftban_atomic_write","nftban_atomic_append"),
                 "cli/lib/nftban/lib/log_append.sh":("nftban_log_line","nftban_log_append","nftban_log_tee")}
CALLS={}
def callsites(func):
    if func in CALLS: return CALLS[func]
    rx=re.compile(r'(?:^|[\s;&|({`!])'+re.escape(func)+r'(?=\s|$|;|\)|\|)')
    res=[]
    for p,lines in files.items():
        live=LIVE[p]
        for i,l in enumerate(lines,1):
            if func not in l or not live[i-1] or FUNC.match(l): continue
            m=mask(l)
            for r in rx.finditer(l):
                st=r.start()+ (0 if l[r.start()]==func[0] else 1)
                if not m[st]: continue
                before=l[:st].rstrip()
                if re.search(r'(export\s+-f|declare\s+-[fF]|typeset\s+-f|command\s+-v|\btype|unset\s+-f|\btrap\s+\S*|-F)\s*(?:\S+\s+)*$',before) and not before.endswith(("&&","||",";","then","do","{","(")): continue
                words=split_cmd(l,st+len(func),m)
                res.append((p,i,FFUNC[p][i-1],words))
                break
    CALLS[func]=res
    return res
def expand(w,ctx,stack,depth):
    """returns list of (string, reasons:set, via:list). w = raw shell word"""
    p,func,line=ctx
    if depth>16: return [(w,{"resolution depth exceeded"},[])]
    # command substitution as a whole
    ws=w.strip()
    if ws.startswith('"') and ws.endswith('"') and ws.count('"')==2: ws=ws[1:-1]
    if ws.startswith("$(") and ws.endswith(")") and ws.count("$(")==1:
        inner=re.sub(r'\s[0-9]*>>?\s*\S+','',ws[2:-1]).strip()
        inner=re.split(r'\s(?:\|\||&&|\|)\s',inner)[0]
        if inner.startswith("mktemp"):
            try: a=shlex.split(inner)
            except Exception: a=inner.split()
            d=None;t=None;k=1
            while k<len(a):
                x=a[k]
                if x in ("-p","--tmpdir") and k+1<len(a): d=a[k+1]; k+=2; continue
                if x.startswith("--tmpdir="): d=x.split("=",1)[1]
                elif x.startswith("-p") and len(x)>2: d=x[2:]
                elif not x.startswith("-"): t=x
                k+=1
            if t and "/" in t and not d: base=os.path.dirname(t)
            elif d: base=d
            else: return [("/tmp/<mktemp>",set(),[])]
            return [(s.rstrip("/")+"/<mktemp>",r,v) for s,r,v in expand(base,ctx,stack,depth+1)]
        if inner.startswith("dirname"):
            arg=inner[len("dirname"):].strip()
            if arg.startswith("--"): arg=arg[2:].strip()
            return [(os.path.dirname(s.rstrip("/")) if s.startswith("/") else s,r,v) for s,r,v in expand(arg,ctx,stack,depth+1)]
        if re.match(r'(cd|pwd)\b',inner) or "BASH_SOURCE" in inner or re.search(r'\$0\b',inner): return [("<scriptdir>",set(),[])]
        fn=inner.split()[0] if inner.split() else ""
        if fn in FBODY and ("ret",fn) not in stack:
            out=[]
            for (fp,fl,fw) in FBODY[fn][:6]:
                out+=expand(fw,(fp,fn,fl),stack|{("ret",fn)},depth+1)
            if out: return [(a,r,["$(%s)"%fn]+v) for a,r,v in out]
        return [("<dyn:%s>"%fn[:30],{"command output: $(%s ...)"%fn[:30]},[])]
    # tokenise the word into literal parts and expansions
    parts=[]; i=0; s=ws; buf=""
    while i<len(s):
        c=s[i]
        if s.startswith("${",i):
            j=i+2; d=1
            while j<len(s) and d:
                if s.startswith("${",j): d+=1; j+=2; continue
                if s[j]=="}": d-=1
                j+=1
            parts.append(("lit",buf)); buf=""
            parts.append(("brace",s[i+2:j-1])); i=j; continue
        if s.startswith("$(",i):
            j=i+2; d=1
            while j<len(s) and d:
                if s[j]=="(": d+=1
                elif s[j]==")": d-=1
                j+=1
            parts.append(("lit",buf)); buf=""
            parts.append(("cmd",s[i:j])); i=j; continue
        if c=="$" and i+1<len(s) and (s[i+1].isalnum() or s[i+1]=="_"):
            j=i+1
            if s[j].isdigit(): j+=1
            else:
                while j<len(s) and (s[j].isalnum() or s[j]=="_"): j+=1
            parts.append(("lit",buf)); buf=""
            parts.append(("brace",s[i+1:j])); i=j; continue
        if c=="$" and i+1<len(s) and s[i+1] in "$!": buf+="<pid>"; i+=2; continue
        buf+=c; i+=1
    parts.append(("lit",buf))
    combos=[("",set(),[])]
    for kind,val in parts:
        if kind=="lit":
            v=strip_quotes(val)
            combos=[(a+v,r,vv) for a,r,vv in combos]; continue
        if kind=="cmd":
            if len(parts)>3 or any(k=="lit" and v.strip('"') for k,v in parts):
                inner=val[2:-1].strip()
                if re.search(r'BASH_SOURCE|\$0\b|^cd\b|pwd',inner): sub=[("<scriptdir>",set(),[])]
                elif inner.startswith(("dirname","mktemp","basename")): sub=expand(val,ctx,stack,depth+1)
                elif DATESAFE.match(inner): sub=[("<slashfree:date>",set(),[])]
                else: sub=[("<dyn:%s>"%(inner.split()[0] if inner.split() else ""),set(),[])]
            else:
                sub=expand(val,ctx,stack,depth+1)
        else:
            sub=param(val,ctx,stack,depth+1)
        new=[]
        for a,r,vv in combos:
            for b,r2,vv2 in sub:
                new.append((a+b,r|r2,vv+vv2))
        combos=new[:32]
    return combos
def param(body,ctx,stack,depth):
    p,func,line=ctx
    m=re.match(r'^([A-Za-z_]\w*|[0-9]+|#|@|\*)(.*)$',body,re.S)
    if not m: return [("${"+body+"}",{"unparsed expansion"},[])]
    name,rest=m.group(1),m.group(2)
    op=None;arg=None
    for o in (":-",":=","-","=",":+","+","%%","%","##","#","//","/",":"):
        if rest.startswith(o): op=o; arg=rest[len(o):]; break
    base=value(name,ctx,stack,depth)
    out=[]
    for s,r,vv in base:
        unset = s is None
        if op in (":-",":=","-","="):
            if unset or (op.startswith(":") and s==""):
                out+=expand(arg,ctx,stack,depth+1); continue
            out.append((s,r,vv)); continue
        if op=="//" and SLASHFREE_SUBST.match(arg or ""):
            # ${x//[^SET]/R}: every char outside SET (which has no "/") becomes R (no "/").
            # Without "." in SET and R the value cannot be "." or ".." either (nodot).
            nodot = "." not in arg
            out.append(("<slashfree:nodot>" if nodot else "<slashfree:subst>",r,vv)); continue
        if op in ("##","#") and arg=="*/" and (unset or "$" in s or "<" in s):
            out.append(("<slashfree:basename>",r,vv)); continue
        if unset:
            out.append(("$"+name,r,vv)); continue
        if op in ("%","%%") and arg in ("/*",):
            out.append((os.path.dirname(s),r,vv)); continue
        if op in ("##","#") and arg=="*/":
            out.append((os.path.basename(s),r,vv)); continue
        if op in ("%","%%"):
            pat=strip_quotes(arg).replace("*","")
            out.append((s[:-len(pat)] if pat and s.endswith(pat) else s,r,vv)); continue
        if op in (":+","+"):
            out+=expand(arg,ctx,stack,depth+1); continue
        if op: out.append((s+"<"+op+">",r|{"transformed expansion"},vv)); continue
        out.append((s,r,vv))
    return out[:32]
def value(name,ctx,stack,depth):
    """returns list of (string|None, reasons, via); None = unset"""
    p,func,line=ctx
    key=(p,func,name)
    if key in stack: return [(None,set(),[])]
    st=stack|{key}
    if name.isdigit() or (func and name in FPOS.get(func,{})):
        if name.isdigit(): idx,dflt=int(name),None
        else: idx,dflt=FPOS[func][name]
        if not func: return [("$"+name,{"script argument $%s"%name},[])]
        # The named safe writers' own positional arguments are not re-resolved per caller:
        # each caller's call is its own row, classified as the helper kind, and following the
        # argument into the body reported the helper's internal mv -T as an unresolved write
        # into the caller's directory. Only the functions listed in SAFE_WRITER_FNS (each
        # with its own refusal tests in file_ops_nofollow_v1241_test.sh) stop here; any other
        # function, in that file or elsewhere, is resolved from its call sites as before.
        if func in SAFE_WRITER_FNS.get(p,()): return [("$"+name,{"safe-writer argument $%s (classified at the caller's %s call)"%(name,func)},[])]
        calls=callsites(func)
        if not calls:
            if dflt: return [(a,r|{"default only (no call site)"},v) for a,r,v in expand(dflt,ctx,st,depth+1)]
            why=("operator CLI argument (dispatched command %s, $%d)" if re.match(r'(nftban_)?cmd_|nftban_cmd_|.*_main$',func) else "function %s: no static call site for $%d (indirect/dynamic dispatch)")%(func,idx)
            return [("$"+name,{why},[])]
        out=[]
        for cp,cl,cf,words in calls[:60]:
            fw=[j for j,x in enumerate(words[:idx]) if x in ('"$@"','$@','"${@}"','"$*"')]
            if fw and cf:
                j=fw[0]
                out+=[(a,r,["%s:%d(fwd)"%(cp,cl)]+v) for a,r,v in expand("$%d"%(idx-j),(cp,cf,cl),st,depth+1)]
                continue
            if len(words)<idx:
                if dflt: out+=[(a,r,["%s:%d"%(cp,cl)]+v) for a,r,v in expand(dflt,(cp,cf,cl),st,depth+1)]
                else: out.append(("$"+name,{"call %s:%d passes no argument $%d"%(cp,cl,idx)},[]))
                continue
            out+=[(a,r,["%s:%d"%(cp,cl)]+v) for a,r,v in expand(words[idx-1],(cp,cf,cl),st,depth+1)]
        return out[:48]
    d=defs_for(p,func,name,line)
    if d is not None:
        out=[]
        for w in d: out+=expand(w,ctx,st,depth+1)
        return out
    if name in G: return [(G[name],set(),[])]
    if (p,name) in LOOPV:
        lst=LOOPV[(p,name)].strip()
        if lst.startswith(("$(","`")): return [("$"+name,{"loop over command output"},[])]
        out=[]
        try: ws=shlex.split(lst,posix=False)
        except Exception: ws=lst.split()
        for w in ws[:8]: out+=expand(w,ctx,st,depth+1)
        return out or [("$"+name,{"empty loop list"},[])]
    if name in READVARS[p]: return [("$"+name,{"read from input"},[])]
    if name in GV:
        out=[]
        for w in sorted(GV[name]):
            # global definition from another file: resolve in a neutral context
            out+=expand(w,(p,None,10**9),st,depth+1)
        return out
    return [(None,{"unset in repo"},[])]
# ---------------------------------------------------------------- slash-free components
# Values that cannot contain "/": $RANDOM, $$ (<pid>), ${x##*/} (<slashfree:basename>),
# ${x//[^SET]/R} with no "/" in SET or R (<slashfree:subst>), and
# $(date +FMT) with a format of slash-free conversions only. A last path component made of
# such values next to a non-dot literal cannot leave its directory (no "/", not "." or "..").
DATESAFE=re.compile(r"""^date(?:\s+-u)?\s+['"]?\+[%YmdHMSsFTjuVGgz_.:-]+['"]?$""")
SLASHFREE_SUBST=re.compile(r'^\[\^[^\]/]+\]/[^/]*$')
SLASHFREE=re.compile(r'\$RANDOM|\$\{RANDOM\}|<pid>|<slashfree:[a-z]+>')
def dir_literal(r):
    """Every path component is literal, or slash-free values next to a non-dot literal, or a
    single nodot value; at least one component varies (otherwise the row is already resolved)."""
    if not r.startswith("/") or "*" in r: return False
    varied=False
    for c in r.split("/")[1:]:
        rest=SLASHFREE.sub("",c)
        if rest==c:
            if "$" in c or "<" in c or "`" in c: return False
            continue
        varied=True
        if "$" in rest or "<" in rest or "`" in rest: return False
        if rest.strip(".")=="" and "<slashfree:nodot>" not in c: return False
    return varied
# ---------------------------------------------------------------- main
for p,lines in sorted(files.items()):
    live=LIVE[p]
    for i,l in enumerate(lines,1):
        if not live[i-1] or l.strip().startswith("#"): continue
        func=FFUNC[p][i-1]
        ll=l; k=i
        while ll.endswith("\\") and k<len(lines): ll=ll[:-1]+" "+lines[k].strip(); k+=1
        for kind,t in write_sites(ll,None if ll!=l else MASKS[p][i-1]):
            tt=strip_quotes(t)
            if tt in ("/dev/null","-") or tt.startswith(("/dev/","/proc/","/sys/")): continue
            for r,reasons,via in expand(t,(p,func,i),frozenset(),0):
                r=r.replace("//","/")
                vias=" > ".join(via) or "-"
                if r.startswith("<scriptdir>"):
                    print("\t".join(["O",p,str(i),kind,r,"scriptdir"])); continue
                if r.startswith("/") and "$" not in r:
                    if r.startswith(("/dev/","/proc/","/sys/")): continue
                    d,cls=dclass(r)
                    if cls=="NFTBAN": print("\t".join(["R",p,str(i),kind,r,d,vias,l.strip()[:170]]))
                    else: print("\t".join(["O",p,str(i),kind,r,str(d)]))
                elif dir_literal(r):
                    # Directory proven; only the last component varies, and every varying part
                    # of it is slash-free next to a literal, so the write stays in that directory.
                    d,cls=dclass(r)
                    if cls=="NFTBAN": print("\t".join(["R",p,str(i),kind,r,d,vias,l.strip()[:170]]))
                    else: print("\t".join(["O",p,str(i),kind,r,str(d)]))
                else:
                    pre=r.split("$")[0]
                    d,cls=dclass(pre+"x") if pre.startswith("/") else (None,None)
                    why="; ".join(sorted(reasons)) or ("empty value at this line (assigned conditionally/later)" if r=="" else ("relative path (cwd)" if "$" not in r else "unresolved"))
                    print("\t".join(["U",p,str(i),kind,r,why,("IN-SCOPE-PREFIX "+d) if cls=="NFTBAN" else ("prefix "+str(d)),vias,l.strip()[:170]]))
