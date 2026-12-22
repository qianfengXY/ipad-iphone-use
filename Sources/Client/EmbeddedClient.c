// Run only the packaged CLI. The runtime never loads
// Python from the user's PATH, working directory, site packages or PYTHONPATH.
#include <Python.h>
#include <mach-o/dyld.h>
#include <limits.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>

static void check(PyStatus status) {
    if (PyStatus_Exception(status)) Py_ExitStatusException(status);
}

static void add_path(PyConfig *config, const char *root, const char *relative) {
    char path[PATH_MAX];
    if (snprintf(path, sizeof(path), "%s/%s", root, relative) >= sizeof(path)) exit(64);
    wchar_t *dir = Py_DecodeLocale(path, NULL);
    if (!dir) exit(64);
    check(PyWideStringList_Append(&config->module_search_paths, dir));
    PyMem_RawFree(dir);
}

int main(int argc, char **argv) {
    char path[PATH_MAX], executable[PATH_MAX], entry[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0 || !realpath(path, executable)) return 64;
    strcpy(path, executable);
    for (int i = 0; i < 2; i++) {
        char *slash = strrchr(path, '/');
        if (!slash) return 64;
        *slash = '\0';
    }
    if (snprintf(entry, sizeof(entry), "%s/Resources/Client/deviceuse", path) >= sizeof(entry)) return 64;
    argv[0] = entry;

    PyPreConfig pre;
    PyPreConfig_InitIsolatedConfig(&pre);
    pre.utf8_mode = 1;
    check(Py_PreInitialize(&pre));
    PyConfig cfg;
    PyConfig_InitIsolatedConfig(&cfg);
    cfg.write_bytecode = 0;
    cfg.site_import = 0;
    cfg.parse_argv = 0;
    cfg.install_signal_handlers = 1;
    cfg.module_search_paths_set = 1;
    add_path(&cfg, path, "Resources/python313.zip");
    add_path(&cfg, path, "Frameworks");
    check(PyConfig_SetBytesString(&cfg, &cfg.home, path));
    check(PyConfig_SetBytesString(&cfg, &cfg.executable, executable));
    check(PyConfig_SetBytesString(&cfg, &cfg.run_filename, entry));
    check(PyConfig_SetBytesArgv(&cfg, argc, argv));
    check(Py_InitializeFromConfig(&cfg));
    PyConfig_Clear(&cfg);
    return Py_RunMain();
}
