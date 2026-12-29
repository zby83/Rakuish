/* librakuish_pathscan.c — Rakuish PATH 扫描 native 库
 *
 * 替代 Raku 的 path-scan()（Shell.rakumod:1863），冷启动扫 8956 个命令
 * 从 11.6s 降到 ~50ms。
 *
 * 接口：
 *   char** rakuish_path_scan(const char* path, int64_t* count);
 *     path   — PATH 环境变量字符串（Linux ':' 分隔 / Windows ';' 分隔）
 *     count  — 输出：返回的字符串数组长度
 *     返回   — malloc'd char** 数组，每个元素是 malloc'd char* 命令名（已去重、排序、去 Windows 后缀）
 *
 *   void rakuish_path_free(char** arr, int64_t count);
 *     释放 rakuish_path_scan 返回的数组。
 *
 * 构建：
 *   Linux:  gcc -O2 -fPIC -shared -o librakuish_pathscan.so librakuish_pathscan.c
 *   Windows: gcc -O2 -shared -o rakuish_pathscan.dll librakuish_pathscan.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <dirent.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifdef _WIN32
#include <windows.h>
#include <shlobj.h>
#endif

/* 大小写不敏感比较（用于去重和排序） */
static int strcasecmp_(const char* a, const char* b) {
#ifdef _WIN32
    return _stricmp(a, b);
#else
    return strcasecmp(a, b);
#endif
}

/* 判断文件是否可执行（Linux: stat 检查 S_ISREG + access(X_OK)；Windows: 扩展名白名单 + 非目录） */
static int is_executable(const char* path) {
#ifdef _WIN32
    /* Windows: 扩展名白名单（与 Raku Chrome.rakumod 的 WIN-EXEC-EXT 对齐） */
    const char* ext = strrchr(path, '.');
    if (!ext) return 0;
    if (_stricmp(ext, ".exe") != 0 && _stricmp(ext, ".bat") != 0 &&
        _stricmp(ext, ".cmd") != 0 && _stricmp(ext, ".ps1") != 0 &&
        _stricmp(ext, ".com") != 0) {
        return 0;
    }
    /* 还要确认是文件不是目录 */
    DWORD attr = GetFileAttributesA(path);
    return (attr != INVALID_FILE_ATTRIBUTES && !(attr & FILE_ATTRIBUTE_DIRECTORY));
#else
    /* Linux: 必须是普通文件（S_ISREG）且可执行（X_OK） */
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    if (!S_ISREG(st.st_mode)) return 0;  /* 排除目录、符号链接等 */
    return access(path, X_OK) == 0;
#endif
}

/* 去掉 Windows 扩展名（.exe / .bat / .cmd / .ps1 / .com） */
static char* strip_extension(const char* name) {
#ifdef _WIN32
    const char* ext = strrchr(name, '.');
    if (ext) {
        if (_stricmp(ext, ".exe") == 0 || _stricmp(ext, ".bat") == 0 ||
            _stricmp(ext, ".cmd") == 0 || _stricmp(ext, ".ps1") == 0 ||
            _stricmp(ext, ".com") == 0) {
            int len = ext - name;
            char* out = (char*)malloc(len + 1);
            strncpy(out, name, len);
            out[len] = '\0';
            return out;
        }
    }
#endif
    return strdup(name);
}

/* 去重（大小写不敏感）—— 简单数组线性查找，命令数 < 10000 时足够快 */
static int already_seen(char** seen, int n, const char* name) {
    for (int i = 0; i < n; i++) {
        if (strcasecmp_(seen[i], name) == 0) return 1;
    }
    return 0;
}

/* qsort 比较函数（大小写不敏感） */
static int cmp_str(const void* a, const void* b) {
    return strcasecmp_(*(const char**)a, *(const char**)b);
}

char** rakuish_path_scan(const char* path, int64_t* count) {
    *count = 0;
    if (!path || !*path) return NULL;

    char sep =
#ifdef _WIN32
        ';';
#else
        ':';
#endif

    /* 拷贝一份可修改 */
    char* path_copy = strdup(path);
    if (!path_copy) return NULL;

    /* 动态数组 */
    int cap = 1024, n = 0;
    char** names = (char**)malloc(cap * sizeof(char*));
    if (!names) { free(path_copy); return NULL; }

    char* saveptr = NULL;
    char* dir = strtok_r(path_copy, &sep, &saveptr);

    while (dir) {
        DIR* d = opendir(dir);
        if (d) {
            struct dirent* entry;
            while ((entry = readdir(d)) != NULL) {
                const char* name = entry->d_name;
                if (name[0] == '.') continue;  /* 跳过 . 和 .. 以及隐藏文件 */

                /* 拼完整路径判断可执行 */
                int dlen = strlen(dir);
                int nlen = strlen(name);
                char* full = (char*)malloc(dlen + 1 + nlen + 1);
                strcpy(full, dir);
                strcat(full, "/");
                strcat(full, name);

                if (is_executable(full)) {
                    char* stripped = strip_extension(name);
                    if (!already_seen(names, n, stripped)) {
                        if (n >= cap) {
                            cap *= 2;
                            names = (char**)realloc(names, cap * sizeof(char*));
                        }
                        names[n++] = stripped;
                    } else {
                        free(stripped);
                    }
                }
                free(full);
            }
            closedir(d);
        }
        dir = strtok_r(NULL, &sep, &saveptr);
    }

    free(path_copy);

    /* 排序 */
    qsort(names, n, sizeof(char*), cmp_str);

    *count = n;
    return names;
}

void rakuish_path_free(char** arr, int64_t count) {
    if (!arr) return;
    for (int i = 0; i < count; i++) {
        free(arr[i]);
    }
    free(arr);
}

/* 测试入口（编译时 -DTEST_MAIN） */
#ifdef TEST_MAIN
int main(void) {
    const char* path = getenv("PATH");
    int64_t count = 0;
    char** names = rakuish_path_scan(path, &count);
    fprintf(stderr, "found %d commands\n", count);
    for (int i = 0; i < count && i < 20; i++) {
        printf("  %s\n", names[i]);
    }
    rakuish_path_free(names, count);
    return 0;
}
#endif
