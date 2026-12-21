// SwiftBSD-M /rescue/sh. The shell runs unprivileged, using synchronous
// spawn/wait in place of fork. Only expanded argv bytes cross into the kernel.
#include "bsd.h"
#include "../user.h"
#include "sh_list.h"
#include "sh_glob.h"

enum { SCRIPT = 2048, VARIABLES = 1024 };
struct shell {
    char cwd[PATH_MAX], previous[PATH_MAX];
    char vars[VARIABLES]; // packed name=value strings
    unsigned used;
    int status, stop, interrupted, argc;
    char **argv;
    const char *interactive;
    unsigned pending;
};

static struct shell *sh;
static char pending_args[M_WORDS];
_Alignas(8) unsigned char sh_workspace[1536];

static int same(const char *a, const char *b) { return strcmp(a,b) == 0; }
static int letter(char c) { return c == '_' || isalpha(c); }
static int identifier(const char *name, unsigned n) {
    if (!n || !letter(*name)) return 0;
    for (unsigned i = 1; i < n; ++i)
        if (!letter(name[i]) && !isdigit(name[i])) return 0;
    return 1;
}

int sh_status(void) { return sh->status; }
void sh_set_status(int n) { sh->status = n; }
int sh_stop(void) {
    if (!sh->stop && !sh->interrupted && m_call(M_SYS_INTERRUPTED, 0, 0, 0) < 0)
        sh->interrupted = 1;
    if (sh->interrupted) sh->status = 130;
    return sh->stop || sh->interrupted;
}

static char *find(const char *name, unsigned n) {
    for (unsigned i = 0; i < sh->used; i += strlen(sh->vars+i)+1) {
        char *s = sh->vars+i;
        if (!strncmp(s, name, n) && s[n] == '=') return s;
    }
    return NULL;
}

int sh_assign(const char *name, unsigned n, const char *value) {
    if (!identifier(name,n)) return -1;
    char *old = find(name,n);
    unsigned remove = old ? strlen(old)+1 : 0;
    unsigned bytes = value ? n + strlen(value) + 2 : 0;
    if (sh->used-remove + bytes > VARIABLES) return -1;
    if (old) {
        sh->used -= remove;
        memmove(old, old+remove, (sh->vars + sh->used) - old);
    }
    if (value) {
        char *p = sh->vars + sh->used;
        memcpy(p, name, n);
        p[n] = '=';
        strcpy(p+n+1, value);
        sh->used += bytes;
    }
    return 0;
}

static const char *number(unsigned n, char buf[12]) {
    char *p = buf+11;
    *p = 0;
    do { *--p = '0'+n%10; } while ((n/=10));
    return p;
}

static const char *variable(const char *s, unsigned n, char buf[12]) {
    if (n == 1) {
        if (*s == '?') return number(sh->status,buf);
        if (*s == '$') return number(getpid(),buf);
        if (*s == '#') return number(sh->argc-1,buf);
        if (isdigit(*s)) return *s-'0' < sh->argc ? sh->argv[*s-'0'] : "";
    }
    if (n == 3 && !strncmp(s,"PWD",3)) return sh->cwd;
    if (n == 6 && !strncmp(s,"OLDPWD",6)) return sh->previous;
    if (!identifier(s,n)) return NULL;
    char *p = find(s,n);
    if (p) return p+n+1;
    if (n == 4 && !strncmp(s,"HOME",4)) return "/";
    if (n == 4 && !strncmp(s,"PATH",4)) return "/rescue";
    return "";
}

// Build packed words once. Variable values can produce new fields but
// quotes, pipes and redirections in those values are never parsed again.
struct words { char *out; unsigned space, count; };
struct field { char s[M_WORDS]; unsigned n; int keep, glob; };

static int add(struct field *f, char c, int quoted) {
    if (f->n+1 >= sizeof f->s) return -1;
    if (!quoted && (c == '*' || c == '?' || c == '[')) f->glob = 1;
    f->s[f->n++] = c;
    return 0;
}

static int finish(struct field *f, struct words *w) {
    if (!f->keep && !f->n) return 0;
    f->s[f->n] = 0;
    int n = 1;
    if (f->glob && !(f->n == 1 && f->s[0] == '[')) {
        n = sh_glob(sh->cwd, f->s, w->out, w->space);
        if (n < 0) return -1;
    } else {
        if (f->n >= w->space) return -1;
        memcpy(w->out, f->s, f->n+1);
    }
    for (int i = 0; i < n; ++i) {
        unsigned len = strlen(w->out)+1;
        w->out += len;
        w->space -= len;
    }
    w->count += n;
    f->n = f->glob = f->keep = 0;
    return 0;
}

static int run(const char *s, const char *end, char *capture);
static const char *substitute(const char *s, const char *end, char *output) {
    const char *start = s;
    char quote = 0;
    while (s < end) {
        char c = *s++;
        if (c == '\\' && quote != '\'' && s < end) ++s;
        else if (quote) { if (c == quote) quote = 0; }
        else if (c == '"' || c == '\'') quote = c;
        else if (c == '(' || c == ';' || c == '&') return NULL;
        else if (c == ')') {
            int rc = run(start,s-1,output);
            if (rc < 0 || sh->interrupted) return NULL;
            unsigned len = strlen(output);
            while (len && output[len-1] == '\n') output[--len] = 0;
            return s;
        }
    }
    return NULL;
}

static int divider(char c) { return c == '|' || c == '<' || c == '>'; }
static int expand(const char **input, const char *end, struct words *w, int nested) {
    const char *s = *input;
    struct field f = {0};
    char quote = 0;
    int assignment = 0;
    while (s < end && (quote || (!isspace(*s) && !divider(*s)))) {
        char c = *s++;
        if (c == '\\' && quote != '\'') {
            if (s == end) return -1;
            if (*s == '\n') { ++s; continue; }
            if (quote && !strchr("\"$\\\x60",*s) && add(&f,c,1)) return -1;
            if (add(&f,*s++,1)) return -1;
        } else if (c == quote) {
            quote = 0;
        } else if (!quote && (c == '"' || c == '\'')) {
            quote = c;
            f.keep = 1;
        } else if (c == '$' && s < end && quote != '\'') {
            char digits[12], value[M_CAPTURE];
            const char *v;
            if (*s == '(') {
                if (nested || !(s = substitute(s+1,end,value))) return -1;
                v = value;
            } else {
                int brace = *s == '{';
                if (brace) ++s;
                const char *name = s;
                if (s < end && letter(*s)) {
                    while (s < end && (letter(*s) || isdigit(*s))) ++s;
                } else if (s < end && (isdigit(*s) || strchr("?$#",*s))) ++s;
                if (name == s && !brace) {
                    if (add(&f,c,1)) return -1;
                    continue;
                }
                v = variable(name,(unsigned)(s-name),digits);
                if (!v || (brace && (s == end || *s++ != '}'))) return -1;
            }
            for (; *v; ++v) {
                if (!quote && !assignment && isspace(*v)) {
                    if (finish(&f,w)) return -1;
                } else if (add(&f,*v,quote || assignment)) return -1;
            }
        } else {
            if (!quote && !w->count && c == '=' && identifier(f.s,f.n)) assignment = 1;
            if (add(&f,c,quote || assignment)) return -1;
        }
    }
    if (quote || s == *input) return -1;
    *input = s;
    return finish(&f,w);
}

int sh_words(const char *raw, unsigned n, char *out, unsigned capacity) {
    const char *end = raw+n;
    struct words w = {out,capacity,0};
    while (raw < end) {
        if (isspace(*raw)) { ++raw; continue; }
        if (expand(&raw,end,&w,0)) return -1;
    }
    return (int)w.count;
}

static int line(char *buf, unsigned size) {
    unsigned pos = 0;
    int overflow = 0;
    for (;;) {
        char chunk[M_IO_MAX];
        int n = read(0,chunk,sizeof chunk);
        if (n <= 0) {
            if (n < 0 && errno == M_EINTR) sh->interrupted = 1;
            if (!pos || n < 0) return n;
            break;
        }
        if (pos+(unsigned)n >= size) overflow = 1;
        if (!overflow) {
            memcpy(buf+pos,chunk,n);
            pos += n;
        }
        if (chunk[n-1] == '\n') break;
    }
    if (overflow) return -2;
    buf[pos] = 0;
    return (int)pos;
}

static int builtin(char *name, char *arg, unsigned argc) {
    if (same(name,":")) return 0;
    if (same(name,"exit")) {
        int code = sh->status;
        if (argc > 1) {
            char *end;
            code = strtol(arg,&end,10);
            if (!*arg || *end || argc > 2) { warnx("exit: expected a status"); return 2; }
        }
        sh->stop = 1;
        return code & 255;
    }
    if (same(name,"cd")) {
        char digits[12];
        if (argc == 1) arg = (char *)variable("HOME",4,digits);
        int back = same(arg,"-");
        if (back) arg = sh->previous;
        if (argc > 2 || m_call(M_SYS_CHDIR,(unsigned)arg,strlen(arg),0)) {
            warnx("cd: %s: cannot change directory",arg);
            return 1;
        }
        strcpy(sh->previous,sh->cwd);
        if (m_call(M_SYS_GETCWD,(unsigned)sh->cwd,0,0)) return 1;
        if (back) puts(sh->cwd);
        return 0;
    }
    if (same(name,"read")) {
        char value[512];
        if (argc != 2 || !identifier(arg,strlen(arg))) { warnx("usage: read name"); return 2; }
        int n = line(value,sizeof value);
        if (n <= 0) return 1;
        if (value[n-1] == '\n') value[n-1] = 0;
        return sh_assign(arg,strlen(arg),value) ? 1 : 0;
    }
    if (same(name,"unset")) {
        while (--argc) {
            if (sh_assign(arg,strlen(arg),NULL)) return 1;
            arg += strlen(arg)+1;
        }
        return 0;
    }
    if (same(name,"set") && argc == 1) {
        for (unsigned i = 0; i < sh->used; i += strlen(sh->vars+i)+1)
            puts(sh->vars+i);
        return 0;
    }
    if (same(name,"help")) {
        puts("SwiftBSD-M sh   cd  pwd  read  set  unset  exit  :");
        puts("name=value  $name  $?  $(command)  *  ?  |  <  >  >>  ;  &&  ||");
        puts("if then else fi   for in do done   while   until");
        puts("rescue --list for commands. Ctrl-C interrupts, Ctrl-D exits.");
        return 0;
    }
    char *eq = strchr(name,'=');
    if (eq && identifier(name,eq-name)) {
        if (argc != 1 || sh_assign(name,eq-name,eq+1)) {
            warnx("assignment failed");
            return 2;
        }
        return 0;
    }
    return -1;
}

static int run(const char *s, const char *end, char *capture) {
    const char *start = s;
    struct m_pipeline job = { .count = 1, .capture = capture != NULL };
    struct words w = { job.argv, sizeof job.argv, 0 };
    while (s < end) {
        if (isspace(*s)) { ++s; continue; }
        if (*s == '#') {
            while (s < end && *s != '\n') ++s;
            continue;
        }
        if (*s == '|') {
            if (!w.count || job.count == M_STAGES || *job.output) return -1;
            ++s;
            ++job.count;
            w.count = 0;
        } else if (*s == '<' || *s == '>') {
            int input = *s++ == '<';
            char *path = input ? job.input : job.output;
            if (*path || (input && job.count != 1)) return -1;
            if (!input && s < end && *s == '>') { job.append = 1; ++s; }
            while (s < end && isspace(*s)) ++s;
            struct words dest = { path, PATH_MAX, 0 };
            if (expand(&s,end,&dest,capture != NULL) || dest.count != 1 || !*path) return -1;
        } else {
            if (expand(&s,end,&w,capture != NULL) || w.count > M_ARGS) return -1;
            job.argc[job.count-1] = w.count;
        }
    }
    if (!w.count || sh->interrupted) return -1;
    if (!capture && job.count == 1 && !*job.input && !*job.output) {
        // Defer a standalone script until the interactive parse has
        // unwound. This lets it reuse the line buffer and loop workspace.
        if (sh->interactive && start == sh->interactive && w.count > 1 &&
            (same(job.argv,"sh") || same(job.argv,"/rescue/sh") || same(job.argv,"."))) {
            const char *tail = end;
            while (isspace(*tail)) ++tail;
            if (!*tail) {
                memcpy(pending_args,job.argv,sizeof pending_args);
                sh->pending = w.count;
                return 0;
            }
        }
        int code = builtin(job.argv,job.argv+strlen(job.argv)+1,w.count);
        if (code >= 0) return code;
    }
    int rc = m_call(M_SYS_RUN,(unsigned)&job,sizeof job,0);
    if (rc == -M_EINTR) sh->interrupted = 1;
    if (capture && rc >= 0) strcpy(capture,job.result);
    return rc;
}

int sh_command(const char *s, unsigned n) {
    int rc = run(s,s+n,NULL);
    if (sh->interrupted) return 130;
    if (rc >= 0) return rc;
    warnx("bad expansion or command too large");
    return 2;
}

static void evaluate(const char *text) {
    int rc = sh_list(text,1);
    if (rc) {
        warnx("%s", rc == -2 ? "shell limit exceeded" : "syntax error");
        sh->status = 2;
    }
}

static int script(int fd, char *buf) {
    unsigned size = 0;
    while (size <= SCRIPT) {
        int n = read(fd,buf+size,SCRIPT+1-size);
        if (n < 0 || memchr(buf+size,0,n)) return -1;
        if (!n) { buf[size] = 0; return 0; }
        size += n;
    }
    return -1;
}

static int run_file(int argc, char **argv, char *buf) {
    if (argc > 1 && same(argv[1],"-c")) {
        if (argc < 3) { warnx("usage: sh -c command [name [args ...]]"); return 2; }
        if (argc >= 4) { sh->argv = argv+3; sh->argc = argc-3; }
        evaluate(argv[2]);
    } else if (argc > 1 || !m_call(M_SYS_TTY,0,0,0)) {
        int fd = 0;
        if (argc > 1) {
            sh->argc = argc-1;
            sh->argv = argv+1;
            fd = open(argv[1],O_RDONLY);
            if (fd < 0) { warn("%s",argv[1]); return 127; }
        }
        int rc = script(fd,buf);
        if (fd) close(fd);
        if (rc) { warnx("cannot read script (limit 2048 text bytes)"); return 2; }
        evaluate(buf);
    }
    return sh->status;
}

static void pending_script(char *buf) {
    char *args[M_ARGS+1] = {pending_args};
    unsigned n = sh->pending;
    sh->pending = 0;
    for (unsigned j = 1; j < n; ++j) args[j] = args[j-1]+strlen(args[j-1])+1;
    struct shell *parent = sh, script = { .argv = args, .argc = 1 };
    int argc = parent->argc;
    char **argv = parent->argv;
    if (!same(args[0],".")) {
        sh = &script;
        strcpy(sh->cwd,parent->cwd);
    }
    parent->status = run_file(n,args,buf);
    if (sh != parent && !same(sh->cwd,parent->cwd)) {
        if (m_call(M_SYS_CHDIR,(unsigned)parent->cwd,strlen(parent->cwd),0)) {
            warnx("cannot restore directory");
            parent->stop = 1;
            parent->status = 1;
        }
    }
    sh = parent;
    sh->argv = argv;
    sh->argc = argc;
}

int sh_main(int argc, char **argv) {
    struct shell session = { .argc = 1, .argv = argv, .cwd = "/" };
    char buf[SCRIPT+1];
    sh = &session;
    if (argc > 1 || !m_call(M_SYS_TTY,0,0,0)) return run_file(argc,argv,buf);
    unsigned used = 0;
    while (!sh->stop) {
        sh->interrupted = 0;
        fputs(used ? "> " : "rescue$ ",stderr);
        fflush(stderr);
        int n = line(buf+used,sizeof buf-used);
        if (sh->interrupted) { used = 0; sh->status = 130; continue; }
        if (n == -2) { warnx("input too long"); used = 0; sh->status = 2; continue; }
        if (n <= 0) {
            if (used) { warnx("unexpected EOF"); return 2; }
            fputc('\n',stderr);
            break;
        }
        used += n;
        if (sh_list(buf,0) == 1) continue;
        const char *start = buf;
        while (isspace(*start)) ++start;
        sh->interactive = start;
        evaluate(buf);
        sh->interactive = NULL;
        if (sh->pending) pending_script(buf);
        used = 0;
    }
    return sh->status;
}
