/* librakuish_search.c — Rakuish 内置搜索 native 库（1.53.0 / ADR-0107）
 *
 * 替代内置搜索的纯 Raku 慢路径：
 *   · walk-files 的目录枚举（跳过隐藏项 / SKIP-DIRS / 符号链接目录）
 *   · find-text 的读文件、二进制嗅探、UTF-8 校验、字面量匹配与行定位
 *
 * 接口（输出写入调用方缓冲区，不跨 DLL 返回堆内存）：
 *   int64_t rakuish_walk_files(const char* root, int64_t max, int64_t hidden,
 *                              char* out, int64_t cap);
 *     root   — 根目录（UTF-8）
 *     max    — 最多返回多少个文件
 *     hidden — 非 0 时纳入隐藏项（SKIP-DIRS 始终跳过）
 *     out/cap — 输出缓冲区与容量（可为 NULL/0 仅查询所需字节数）
 *     返回   — 所需字节数：NUL 结尾的相对路径依次拼接（正斜杠、UTF-8）；
 *              0 表示没有文件。cap 不足时不写入。
 *
 *   int64_t rakuish_scan_file(const char* path, const char* needle,
 *                             int64_t needle_len, int64_t flags,
 *                             int64_t max_bytes, char* out, int64_t cap);
 *     path       — 文件路径（UTF-8）
 *     needle     — 字面量模式（UTF-8 字节）
 *     needle_len — needle 的字节长度
 *     flags      — bit0 = ignore-case（仅折叠 ASCII），bit1 = word（整词）
 *     max_bytes  — 文件大于该值则跳过（与 Raku read-text 一致）
 *     out/cap    — 输出缓冲区与容量（可为 NULL/0 仅查询所需字节数）
 *     返回       — 所需字节数：每命中行依次写入「行号字符串\0行文本\0」
 *                  （行文本不含 \n，已去尾部 \r）；0 表示无命中。
 *
 *   int64_t rakuish_list_dir(const char* path, int64_t all,
 *                            char* out, int64_t cap);
 *     path   — 目录路径（UTF-8）
 *     all    — 非 0 时纳入隐藏项
 *     out/cap — 输出缓冲区与容量（可为 NULL/0 仅查询所需字节数）
 *     返回   — 所需字节数：每项依次写入「名称\0」+「d 或 f」+「\0」；
 *              0 表示目录不存在/为空/无法打开。
 *              用于补全：只要名称和 is-dir 布尔，不构造 IO::Path。
 *
 *   int64_t rakuish_fuzzy_words(const char* needle, int64_t needle_len,
 *                               const char* cands_blob, int64_t blob_len,
 *                               char* out, int64_t cap);
 *     needle/cands_blob — 同上；过滤出有子序列命中的候选词
 *     out/cap           — 输出缓冲区（NUL 分隔 UTF-8，cap=0 仅查询所需字节数）
 *     返回              — 所需字节数；按 (rank, 字典序) 排好并取前 50 条
 *     用途              — 一次调用完成打分 + 去重 + 排序 + head(limit)，
 *                         避免把 1678 条分数回传 Raku 再排序。
 *
 * 语义与 Raku 实现对齐：
 *   · 大于 max_bytes / 含 NUL / 非合法 UTF-8 → 该文件无命中；
 *   · 只做字面量匹配（正则留给 Raku），同一行多次命中只出一行；
 *   · 行号 1 起，\r\n 与 \n 同样断行。
 *   · 目录枚举不跟随符号链接目录（is-dir 对 reparse point 为 0）。
 *
 * 构建：
 *   Linux:   gcc -O2 -fPIC -shared -o librakuish_search.so librakuish_search.c
 *   Windows: gcc -O2 -shared -o rakuish_search.dll librakuish_search.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifdef _WIN32
#include <windows.h>
#include <wchar.h>
#else
#include <dirent.h>
#endif

/* ── 动态字符串数组 ───────────────────────────────────────────────── */

typedef struct {
    char** items;
    int64_t n;
    int64_t cap;
} StrVec;

static int vec_push(StrVec* v, char* s) {
    if (v->n >= v->cap) {
        int64_t ncap = v->cap ? v->cap * 2 : 64;
        char** ni = (char**)realloc(v->items, (size_t)ncap * sizeof(char*));
        if (!ni) return 0;
        v->items = ni;
        v->cap = ncap;
    }
    v->items[v->n++] = s;
    return 1;
}

/* ── 通用路径/名称工具 ────────────────────────────────────────────── */

static int is_skipped_dir(const char* name) {
    static const char* skip[] = {
        ".git", ".hg", ".svn", ".bzr", "node_modules", ".rakuish",
        ".venv", "__pycache__", ".idea", ".vscode"
    };
    for (size_t i = 0; i < sizeof(skip) / sizeof(skip[0]); i++) {
        if (strcmp(name, skip[i]) == 0) return 1;
    }
    return 0;
}

static char* join_slash(const char* a, const char* b) {
    size_t la = strlen(a);
    size_t lb = strlen(b);
    if (la == 0) {
        char* r = (char*)malloc(lb + 1);
        if (!r) return NULL;
        memcpy(r, b, lb + 1);
        return r;
    }
    if (lb == 0) {
        char* r = (char*)malloc(la + 1);
        if (!r) return NULL;
        memcpy(r, a, la + 1);
        return r;
    }
    char* r = (char*)malloc(la + 1 + lb + 1);
    if (!r) return NULL;
    memcpy(r, a, la);
    r[la] = '/';
    memcpy(r + la + 1, b, lb + 1);
    return r;
}

/* ── UTF-8 校验（与 Raku Buf.decode('utf-8') 对齐：非法即整文件跳过） ── */

static int utf8_valid(const unsigned char* s, size_t n) {
    size_t i = 0;
    while (i < n) {
        unsigned char c = s[i];
        if (c < 0x80) { i++; continue; }
        if (c >= 0xC2 && c <= 0xDF) {
            if (i + 1 >= n || (s[i + 1] & 0xC0) != 0x80) return 0;
            i += 2;
        }
        else if (c >= 0xE0 && c <= 0xEF) {
            if (i + 2 >= n) return 0;
            unsigned char c1 = s[i + 1], c2 = s[i + 2];
            if ((c1 & 0xC0) != 0x80 || (c2 & 0xC0) != 0x80) return 0;
            if (c == 0xE0 && c1 < 0xA0) return 0;
            if (c == 0xED && c1 >= 0xA0) return 0;
            i += 3;
        }
        else if (c >= 0xF0 && c <= 0xF4) {
            if (i + 3 >= n) return 0;
            unsigned char c1 = s[i + 1], c2 = s[i + 2], c3 = s[i + 3];
            if ((c1 & 0xC0) != 0x80 || (c2 & 0xC0) != 0x80 ||
                (c3 & 0xC0) != 0x80) return 0;
            if (c == 0xF0 && c1 < 0x90) return 0;
            if (c == 0xF4 && c1 >= 0x90) return 0;
            i += 4;
        }
        else {
            return 0;
        }
    }
    return 1;
}

/* ── 字面量匹配 ───────────────────────────────────────────────────── */

static inline unsigned char fold_ascii(unsigned char c) {
    return (c >= 'A' && c <= 'Z') ? (unsigned char)(c + 32) : c;
}

static inline int is_word_byte(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '_' || c >= 0x80;
}

static int line_has_hit(const unsigned char* line, size_t len,
                        const unsigned char* needle, size_t nlen,
                        int ignore_case, int word) {
    if (nlen == 0 || nlen > len) return 0;
    size_t last = len - nlen;
    size_t i = 0;

    while (i <= last) {
        if (ignore_case) {
            unsigned char want = fold_ascii(needle[0]);
            while (i <= last && fold_ascii(line[i]) != want) i++;
            if (i > last) return 0;
            size_t k = 1;
            for (; k < nlen; k++) {
                if (fold_ascii(line[i + k]) != fold_ascii(needle[k])) break;
            }
            if (k == nlen) {
                if (!word) return 1;
                int left_ok  = (i == 0) || !is_word_byte(line[i - 1]);
                int right_ok = (i + nlen == len) || !is_word_byte(line[i + nlen]);
                if (left_ok && right_ok) return 1;
            }
            i++;
        }
        else {
            const unsigned char* p = (const unsigned char*)memchr(
                line + i, needle[0], last - i + 1);
            if (!p) return 0;
            i = (size_t)(p - line);
            if (nlen == 1 || memcmp(line + i, needle, nlen) == 0) {
                if (!word) return 1;
                int left_ok  = (i == 0) || !is_word_byte(line[i - 1]);
                int right_ok = (i + nlen == len) || !is_word_byte(line[i + nlen]);
                if (left_ok && right_ok) return 1;
            }
            i++;
        }
    }
    return 0;
}

/* ── 文件打开 / 大小（Windows 走宽字符，非 ASCII 路径也安全） ─────── */

#ifdef _WIN32

static wchar_t* utf8_to_wide(const char* s) {
    if (!s) return NULL;
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, NULL, 0);
    if (n <= 0) return NULL;
    wchar_t* w = (wchar_t*)malloc((size_t)n * sizeof(wchar_t));
    if (!w) return NULL;
    if (MultiByteToWideChar(CP_UTF8, 0, s, -1, w, n) <= 0) { free(w); return NULL; }
    return w;
}

static char* wide_to_utf8(const wchar_t* w) {
    if (!w) return NULL;
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    if (n <= 0) return NULL;
    char* s = (char*)malloc((size_t)n);
    if (!s) return NULL;
    if (WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL) <= 0) {
        free(s);
        return NULL;
    }
    return s;
}

static wchar_t* wjoin_slash(const wchar_t* a, const wchar_t* b) {
    size_t la = wcslen(a);
    size_t lb = wcslen(b);
    if (la == 0) {
        wchar_t* r = (wchar_t*)malloc((lb + 1) * sizeof(wchar_t));
        if (!r) return NULL;
        memcpy(r, b, (lb + 1) * sizeof(wchar_t));
        return r;
    }
    if (lb == 0) {
        wchar_t* r = (wchar_t*)malloc((la + 1) * sizeof(wchar_t));
        if (!r) return NULL;
        memcpy(r, a, (la + 1) * sizeof(wchar_t));
        return r;
    }
    wchar_t* r = (wchar_t*)malloc((la + 1 + lb + 1) * sizeof(wchar_t));
    if (!r) return NULL;
    memcpy(r, a, la * sizeof(wchar_t));
    r[la] = L'/';
    memcpy(r + la + 1, b, (lb + 1) * sizeof(wchar_t));
    return r;
}

static int is_skipped_dir_w(const wchar_t* name) {
    static const wchar_t* skip[] = {
        L".git", L".hg", L".svn", L".bzr", L"node_modules", L".rakuish",
        L".venv", L"__pycache__", L".idea", L".vscode"
    };
    for (size_t i = 0; i < sizeof(skip) / sizeof(skip[0]); i++) {
        if (wcscmp(name, skip[i]) == 0) return 1;
    }
    return 0;
}

static FILE* open_path(const char* path) {
    wchar_t* w = utf8_to_wide(path);
    if (!w) return NULL;
    FILE* f = _wfopen(w, L"rb");
    free(w);
    return f;
}

static int64_t file_size(FILE* f) {
    if (_fseeki64(f, 0, SEEK_END) != 0) return -1;
    int64_t sz = _ftelli64(f);
    _fseeki64(f, 0, SEEK_SET);
    return sz;
}

#else

static FILE* open_path(const char* path) {
    return fopen(path, "rb");
}

static int64_t file_size(FILE* f) {
    if (fseek(f, 0, SEEK_END) != 0) return -1;
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    return (int64_t)sz;
}

static int entry_kind_posix(const char* full) {
    struct stat st;
    if (lstat(full, &st) != 0) return 0;
    if (S_ISLNK(st.st_mode)) {
        struct stat t;
        if (stat(full, &t) != 0) return 0;
        if (S_ISDIR(t.st_mode)) return 3;   /* 符号链接目录：跳过 */
        if (S_ISREG(t.st_mode)) return 1;   /* 指向普通文件的符号链接：纳入 */
        return 0;
    }
    if (S_ISDIR(st.st_mode)) return 2;
    if (S_ISREG(st.st_mode)) return 1;
    return 0;
}

#endif

/* ── 目录遍历 ─────────────────────────────────────────────────────── */

#ifdef _WIN32

static char** walk_collect(const char* root, int64_t max, int64_t hidden,
                           int64_t* count) {
    *count = 0;
    if (!root || !*root || max <= 0) return NULL;

    wchar_t* rootw = utf8_to_wide(root);
    if (!rootw) return NULL;

    StrVec out = {0};

    /* 用独立栈结构存宽字符相对路径 */
    wchar_t** stk = NULL;
    int64_t stk_n = 0, stk_cap = 0;
    wchar_t* empty = (wchar_t*)malloc(sizeof(wchar_t));
    if (!empty) { free(rootw); return NULL; }
    empty[0] = L'\0';
    stk = (wchar_t**)malloc(sizeof(wchar_t*));
    if (!stk) { free(empty); free(rootw); return NULL; }
    stk_cap = 1;
    stk[stk_n++] = empty;

    int stop = 0;
    while (stk_n > 0 && !stop) {
        wchar_t* rel = stk[--stk_n];
        wchar_t* full = wjoin_slash(rootw, rel);
        wchar_t* pattern = full ? wjoin_slash(full, L"*") : NULL;
        free(full);
        if (pattern) {
            WIN32_FIND_DATAW fd;
            HANDLE h = FindFirstFileW(pattern, &fd);
            free(pattern);
            if (h != INVALID_HANDLE_VALUE) {
                do {
                    if (out.n >= max) { stop = 1; break; }
                    const wchar_t* name = fd.cFileName;
                    if (wcscmp(name, L".") == 0 || wcscmp(name, L"..") == 0)
                        continue;
                    if (name[0] == L'.' && !hidden) continue;

                    wchar_t* child_rel = wjoin_slash(rel, name);
                    if (!child_rel) continue;

                    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
                        int reparse =
                            (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
                        if (!reparse && !is_skipped_dir_w(name)) {
                            if (stk_n >= stk_cap) {
                                int64_t nc = stk_cap * 2;
                                wchar_t** ns = (wchar_t**)realloc(
                                    stk, (size_t)nc * sizeof(wchar_t*));
                                if (ns) { stk = ns; stk_cap = nc; }
                            }
                            if (stk_n < stk_cap) stk[stk_n++] = child_rel;
                            else free(child_rel);
                        }
                        else {
                            free(child_rel);
                        }
                    }
                    else {
                        char* u = wide_to_utf8(child_rel);
                        free(child_rel);
                        if (u) {
                            if (!vec_push(&out, u)) free(u);
                        }
                    }
                } while (FindNextFileW(h, &fd));
                FindClose(h);
            }
        }
        free(rel);
    }
    while (stk_n > 0) free(stk[--stk_n]);
    free(stk);
    free(rootw);

    *count = out.n;
    return out.items;
}

#else

static char** walk_collect(const char* root, int64_t max, int64_t hidden,
                           int64_t* count) {
    *count = 0;
    if (!root || !*root || max <= 0) return NULL;

    StrVec out = {0};
    char** stk = NULL;
    int64_t stk_n = 0, stk_cap = 0;
    char* empty = strdup("");
    if (!empty) return NULL;
    stk = (char**)malloc(sizeof(char*));
    if (!stk) { free(empty); return NULL; }
    stk_cap = 1;
    stk[stk_n++] = empty;

    int stop = 0;
    while (stk_n > 0 && !stop) {
        char* rel = stk[--stk_n];
        char* dirpath = join_slash(root, rel);
        DIR* d = dirpath ? opendir(dirpath) : NULL;
        free(dirpath);
        if (d) {
            struct dirent* ent;
            while ((ent = readdir(d)) != NULL) {
                if (out.n >= max) { stop = 1; break; }
                const char* name = ent->d_name;
                if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
                if (name[0] == '.' && !hidden) continue;

                char* child_rel = join_slash(rel, name);
                if (!child_rel) continue;
                char* child_full = join_slash(root, child_rel);
                int kind = child_full ? entry_kind_posix(child_full) : 0;
                free(child_full);

                if (kind == 2) {
                    if (!is_skipped_dir(name)) {
                        if (stk_n >= stk_cap) {
                            int64_t nc = stk_cap * 2;
                            char** ns = (char**)realloc(
                                stk, (size_t)nc * sizeof(char*));
                            if (ns) { stk = ns; stk_cap = nc; }
                        }
                        if (stk_n < stk_cap) stk[stk_n++] = child_rel;
                        else free(child_rel);
                    }
                    else {
                        free(child_rel);
                    }
                }
                else if (kind == 1) {
                    if (!vec_push(&out, child_rel)) free(child_rel);
                    if (out.n >= max) { stop = 1; break; }
                }
                else {
                    free(child_rel);
                }
            }
            closedir(d);
        }
        free(rel);
    }
    while (stk_n > 0) free(stk[--stk_n]);
    free(stk);

    *count = out.n;
    return out.items;
}

#endif

/* ── 输出打包：写入调用方提供的缓冲区（不跨 DLL 返回堆内存） ──────── */

int64_t rakuish_walk_files(const char* root, int64_t max, int64_t hidden,
                           char* out, int64_t cap) {
    int64_t count = 0;
    char** arr = walk_collect(root, max, hidden, &count);
    int64_t total = 0;
    for (int64_t i = 0; i < count; i++) {
        if (arr[i]) total += (int64_t)strlen(arr[i]) + 1;
    }
    if (out && total > 0 && cap >= total) {
        char* p = out;
        for (int64_t i = 0; i < count; i++) {
            if (!arr[i]) continue;
            size_t l = strlen(arr[i]) + 1;
            memcpy(p, arr[i], l);
            p += l;
        }
    }
    if (arr) {
        for (int64_t i = 0; i < count; i++) free(arr[i]);
        free(arr);
    }
    return total;
}

/* ── 单文件字面量扫描 ─────────────────────────────────────────────── */

int64_t rakuish_scan_file(const char* path, const char* needle,
                          int64_t needle_len, int64_t flags,
                          int64_t max_bytes, char* out, int64_t cap) {
    if (!path || !*path || !needle || needle_len <= 0 || max_bytes < 1)
        return 0;

    FILE* f = open_path(path);
    if (!f) return 0;
    int64_t sz = file_size(f);
    if (sz <= 0 || sz > max_bytes) { fclose(f); return 0; }

    unsigned char* buf = (unsigned char*)malloc((size_t)sz);
    if (!buf) { fclose(f); return 0; }
    size_t got = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    if (got == 0) { free(buf); return 0; }
    sz = (int64_t)got;

    /* 含 NUL（前 512 字节：二进制嗅探；其余位置为保证文本行可安全打包）
     * 或非法 UTF-8 → 该文件无命中（与 Raku read-text 主体语义一致） */
    int binary = 0;
    for (int64_t i = 0; i < sz; i++) {
        if (buf[i] == 0) { binary = 1; break; }
    }
    if (binary) { free(buf); return 0; }
    if (!utf8_valid(buf, (size_t)sz)) { free(buf); return 0; }

    int ignore_case = (flags & 1) != 0;
    int word = (flags & 2) != 0;
    const unsigned char* n = (const unsigned char*)needle;
    size_t nlen = (size_t)needle_len;

    StrVec v = {0};
    size_t pos = 0;
    int64_t line_no = 0;
    while (pos < (size_t)sz) {
        const unsigned char* nl = (const unsigned char*)memchr(
            buf + pos, '\n', (size_t)sz - pos);
        size_t end = nl ? (size_t)(nl - buf) : (size_t)sz;
        line_no++;
        if (line_has_hit(buf + pos, end - pos, n, nlen, ignore_case, word)) {
            size_t tlen = end - pos;
            if (tlen > 0 && buf[end - 1] == '\r') tlen--;
            char* lno = (char*)malloc(32);
            char* txt = (char*)malloc(tlen + 1);
            if (!lno || !txt) {
                free(lno); free(txt);
                break;
            }
            sprintf(lno, "%lld", (long long)line_no);
            memcpy(txt, buf + pos, tlen);
            txt[tlen] = '\0';
            if (!vec_push(&v, lno)) { free(lno); free(txt); break; }
            if (!vec_push(&v, txt)) {
                free(txt);
                free(v.items[v.n - 1]);
                v.n--;
                break;
            }
        }
        if (!nl) break;
        pos = end + 1;
    }
    free(buf);

    int64_t total = 0;
    for (int64_t i = 0; i < v.n; i++) total += (int64_t)strlen(v.items[i]) + 1;
    if (out && total > 0 && cap >= total) {
        char* p = out;
        for (int64_t i = 0; i < v.n; i++) {
            size_t l = strlen(v.items[i]) + 1;
            memcpy(p, v.items[i], l);
            p += l;
        }
    }
    for (int64_t i = 0; i < v.n; i++) free(v.items[i]);
    free(v.items);
    return total;
}

/* ── 补全用单层目录枚举（名称 + is-dir） ───────────────────────────── */

/* ── 模糊子序列打分（与 Complete.subsequence-rank 对齐） ──────────────
 * 按 UTF-8 码点逐字符左→右贪心扫描：
 *   · 每命中字符基础 8，词首/分隔符/驼峰边界 -4，大小写精确 -1；
 *   · 有缺口罚 4 + 2*gap；末尾加 3*首次命中下标；未命中返回 -1。
 * 与 Raku 版一致，按组合字符（NFG）的第一码点对齐；纯 ASCII / 常规 UTF-8
 * 候选完全一致，带组合附加符的极少数候选由 Raku 层兜底（见 Complete.rakumod）。
 */

static int utf8_decode(const unsigned char* s, size_t len, size_t* pos,
                       uint32_t* cp, size_t* cplen) {
    if (*pos >= len) return 0;
    unsigned char c = s[*pos];
    size_t n = 1;
    uint32_t v;
    if (c < 0x80) { v = c; }
    else if ((c & 0xE0) == 0xC0 && *pos + 1 < len) {
        v = ((uint32_t)(c & 0x1F) << 6) | (s[*pos + 1] & 0x3F);
        n = 2;
    }
    else if ((c & 0xF0) == 0xE0 && *pos + 2 < len) {
        v = ((uint32_t)(c & 0x0F) << 12) |
            ((uint32_t)(s[*pos + 1] & 0x3F) << 6) | (s[*pos + 2] & 0x3F);
        n = 3;
    }
    else if ((c & 0xF8) == 0xF0 && *pos + 3 < len) {
        v = ((uint32_t)(c & 0x07) << 18) |
            ((uint32_t)(s[*pos + 1] & 0x3F) << 12) |
            ((uint32_t)(s[*pos + 2] & 0x3F) << 6) | (s[*pos + 3] & 0x3F);
        n = 4;
    }
    else { v = c; }
    *cp = v;
    *cplen = n;
    *pos += n;
    return 1;
}

static uint32_t fold_codepoint(uint32_t c) {
    return (c >= 'A' && c <= 'Z') ? c + 32 : c;
}

/* 非 ASCII 的大小写折叠：Raku 的 .lc 会做 Unicode 折叠；native 仅对
 * ASCII 与常见 Latin-1 补充字母做轻量折叠，极少数其它字符仍由 Raku 层
 * 判定（fuzzy-words 对非 ASCII needle 直接退回纯 Raku）。 */
static uint32_t fold_latin1(uint32_t c) {
    if (c < 0x80) return fold_codepoint(c);
    if (c >= 0xC0 && c <= 0xDE && c != 0xD7) return c + 32;
    if (c >= 0xDF && c <= 0xFF && c != 0xF7) return c;
    return c;
}

static int is_word_boundary_cp(uint32_t prev, uint32_t cur) {
    if (prev == '-' || prev == '_' || prev == ':' || prev == '/' ||
        prev == '.' || prev == ' ' || prev == '\t') return 1;
    if (prev >= 'a' && prev <= 'z' && cur >= 'A' && cur <= 'Z') return 1;
    return 0;
}

static int64_t fuzzy_rank_one(const unsigned char* needle, size_t nlen,
                              const char* hay) {
    if (nlen == 0 || !hay) return -1;
    size_t hlen = strlen(hay);
    const unsigned char* h = (const unsigned char*)hay;
    size_t hi = 0, hpos = 0;
    int64_t first = -1, prev = -1, score = 0;

    size_t npos = 0;
    while (npos < nlen) {
        uint32_t ncp;
        size_t nlen_cp;
        if (!utf8_decode(needle, nlen, &npos, &ncp, &nlen_cp)) return -1;
        uint32_t nfold = fold_latin1(ncp);
        int found = 0;
        uint32_t prev_cp = 0;
        while (hi < hlen) {
            uint32_t hcp;
            size_t hlen_cp;
            if (!utf8_decode(h, hlen, &hpos, &hcp, &hlen_cp)) break;
            if (fold_latin1(hcp) == nfold) {
                if (first < 0) first = (int64_t)hi;
                int64_t cost = 8;
                if (hi == 0 || is_word_boundary_cp(prev_cp, hcp)) cost -= 4;
                if (hcp == ncp) cost -= 1;
                score += cost;
                if (prev >= 0) {
                    int64_t gap = (int64_t)hi - prev - 1;
                    if (gap > 0) score += 4 + 2 * gap;
                }
                prev = (int64_t)hi;
                hi++;
                found = 1;
                break;
            }
            prev_cp = hcp;
            hi++;
        }
        if (!found) return -1;
    }
    return score + 3 * first;
}

typedef struct {
    int64_t score;
    const char* word;
} RankedWord;

static int ranked_cmp(const void* a, const void* b) {
    const RankedWord* x = (const RankedWord*)a;
    const RankedWord* y = (const RankedWord*)b;
    if (x->score != y->score) return x->score < y->score ? -1 : 1;
    return strcmp(x->word, y->word);
}

int64_t rakuish_fuzzy_words(const char* needle, int64_t needle_len,
                            const char* cands_blob, int64_t blob_len,
                            char* out, int64_t cap) {
    if (!needle || needle_len <= 0 || !cands_blob || blob_len <= 0) return 0;

    const char* p = cands_blob;
    const char* end = cands_blob + blob_len;
    RankedWord* arr = NULL;
    int64_t n = 0, acap = 0;
    while (p < end) {
        const char* z = (const char*)memchr(p, '\0', (size_t)(end - p));
        if (!z) break;
        int64_t score = fuzzy_rank_one(
            (const unsigned char*)needle, (size_t)needle_len, p);
        if (score >= 0) {
            /* 同一词出现多次只保留最小 rank（等价 Raku %best 去重） */
            int dup = 0;
            for (int64_t i = 0; i < n; i++) {
                if (strcmp(arr[i].word, p) == 0) {
                    if (score < arr[i].score) arr[i].score = score;
                    dup = 1;
                    break;
                }
            }
            if (!dup) {
                if (n >= acap) {
                    int64_t nc = acap ? acap * 2 : 64;
                    RankedWord* na = (RankedWord*)realloc(
                        arr, (size_t)nc * sizeof(RankedWord));
                    if (!na) break;
                    arr = na;
                    acap = nc;
                }
                arr[n].score = score;
                arr[n].word = p;
                n++;
            }
        }
        p = z + 1;
    }
    if (n > 1) qsort(arr, (size_t)n, sizeof(RankedWord), ranked_cmp);

    int64_t total = 0;
    int64_t limit = n < 50 ? n : 50;
    for (int64_t i = 0; i < limit; i++) {
        total += (int64_t)strlen(arr[i].word) + 1;
    }
    if (out && total > 0 && cap >= total) {
        char* q = out;
        for (int64_t i = 0; i < limit; i++) {
            size_t l = strlen(arr[i].word) + 1;
            memcpy(q, arr[i].word, l);
            q += l;
        }
    }
    free(arr);
    return total;
}

#ifdef _WIN32

int64_t rakuish_list_dir(const char* path, int64_t all,
                         char* out, int64_t cap) {
    if (!path || !*path) return 0;
    wchar_t* dirw = utf8_to_wide(path);
    if (!dirw) return 0;
    wchar_t* pattern = wjoin_slash(dirw, L"*");
    free(dirw);
    if (!pattern) return 0;

    StrVec v = {0};
    WIN32_FIND_DATAW fd;
    HANDLE h = FindFirstFileW(pattern, &fd);
    free(pattern);
    if (h != INVALID_HANDLE_VALUE) {
        do {
            const wchar_t* name = fd.cFileName;
            if (wcscmp(name, L".") == 0 || wcscmp(name, L"..") == 0) continue;
            if (name[0] == L'.' && !all) continue;
            int isdir = (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0 &&
                        (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0;
            char* u = wide_to_utf8(name);
            char* flag = (char*)malloc(2);
            if (!u || !flag) { free(u); free(flag); break; }
            flag[0] = isdir ? 'd' : 'f';
            flag[1] = '\0';
            if (!vec_push(&v, u)) { free(u); free(flag); break; }
            if (!vec_push(&v, flag)) {
                free(v.items[v.n - 1]); v.n--;
                free(flag);
                break;
            }
        } while (FindNextFileW(h, &fd));
        FindClose(h);
    }

    int64_t total = 0;
    for (int64_t i = 0; i < v.n; i++) total += (int64_t)strlen(v.items[i]) + 1;
    if (out && total > 0 && cap >= total) {
        char* p = out;
        for (int64_t i = 0; i < v.n; i++) {
            size_t l = strlen(v.items[i]) + 1;
            memcpy(p, v.items[i], l);
            p += l;
        }
    }
    for (int64_t i = 0; i < v.n; i++) free(v.items[i]);
    free(v.items);
    return total;
}

#else

int64_t rakuish_list_dir(const char* path, int64_t all,
                         char* out, int64_t cap) {
    if (!path || !*path) return 0;
    DIR* d = opendir(path);
    if (!d) return 0;

    StrVec v = {0};
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        const char* name = ent->d_name;
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;
        if (name[0] == '.' && !all) continue;
        char* full = join_slash(path, name);
        int kind = full ? entry_kind_posix(full) : 0;
        free(full);
        if (kind != 1 && kind != 2) continue;   /* 跳过符号链接目录与特殊文件 */
        char* u = strdup(name);
        char* flag = (char*)malloc(2);
        if (!u || !flag) { free(u); free(flag); break; }
        flag[0] = kind == 2 ? 'd' : 'f';
        flag[1] = '\0';
        if (!vec_push(&v, u)) { free(u); free(flag); break; }
        if (!vec_push(&v, flag)) {
            free(v.items[v.n - 1]); v.n--;
            free(flag);
            break;
        }
    }
    closedir(d);

    int64_t total = 0;
    for (int64_t i = 0; i < v.n; i++) total += (int64_t)strlen(v.items[i]) + 1;
    if (out && total > 0 && cap >= total) {
        char* p = out;
        for (int64_t i = 0; i < v.n; i++) {
            size_t l = strlen(v.items[i]) + 1;
            memcpy(p, v.items[i], l);
            p += l;
        }
    }
    for (int64_t i = 0; i < v.n; i++) free(v.items[i]);
    free(v.items);
    return total;
}

#endif

/* 测试入口（编译时 -DTEST_MAIN，不参与共享库构建） */
#ifdef TEST_MAIN
int main(int argc, char** argv) {
    const char* root = argc > 1 ? argv[1] : ".";
    int64_t max = argc > 2 ? atoll(argv[2]) : 3000;
    int64_t need = rakuish_walk_files(root, max, 0, NULL, 0);
    fprintf(stderr, "bytes=%lld\n", (long long)need);
    if (need > 0) {
        char* buf = (char*)malloc((size_t)need);
        int64_t got = rakuish_walk_files(root, max, 0, buf, need);
        int shown = 0;
        for (int64_t i = 0; i < got; ) {
            const char* s = buf + i;
            size_t l = strlen(s) + 1;
            if (shown < 5) printf("%s\n", s);
            shown++;
            i += (int64_t)l;
        }
        fprintf(stderr, "entries=%d\n", shown);
        free(buf);
    }
    return 0;
}
#endif
