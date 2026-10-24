package io.github.ghostlock.dace.shizuku;

/** Log lines and the final exit code, pushed from the shell-side UserService. */
oneway interface IShizukuCallback {
    void onLog(String line);
    void onComplete(int exitCode);
}
