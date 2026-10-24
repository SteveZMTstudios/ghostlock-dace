package io.github.ghostlock.dace

/**
 * Thin wrapper over libghostlock.so.
 *
 * The exploit itself is target-agnostic C; this object only exposes an entry
 * point and a couple of state probes so the UI can show what happened.
 */
object NativeBridge {

    init {
        System.loadLibrary("ghostlock")
    }

    /**
     * Runs the PoC to completion on the calling thread.
     *
     * The exploit itself is a 64-bit ELF; this process is 32-bit, so the native
     * side spawns it and pumps its stdout into logcat (tag "google_poc_app").
     *
     * @param runnerPath absolute path of the extracted libghostlock64.so.
     * @param mode one of "w1" (--w1-only), "dry" (--dry-run), "spray" (--spray-only).
     * @return the runner's exit code, or a negative shim error code.
     */
    external fun runExploit(runnerPath: String, mode: String): Int

    /**
     * 0 = permissive, 1 = enforcing.
     *
     * An untrusted_app has no sepolicy rule to read selinuxfs, so while
     * ENFORCING the open is denied with EACCES -- which the native side turns
     * into 1 rather than -1, because the denial IS the answer (in permissive the
     * same access is merely audited and succeeds). -1 now really means
     * "selinuxfs not there at all".
     */
    external fun getEnforce(): Int

    /** Our own SELinux domain; readable from any domain, so it never lies. */
    external fun getContext(): String

    external fun getUid(): Int

    external fun getEuid(): Int
}
