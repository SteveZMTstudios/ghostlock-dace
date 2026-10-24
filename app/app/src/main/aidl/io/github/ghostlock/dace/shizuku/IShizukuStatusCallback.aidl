package io.github.ghostlock.dace.shizuku;

/** Coarse progress markers so the watch UI can show which step we are at. */
interface IShizukuStatusCallback {
    void onStatus(String step, String status);
}
