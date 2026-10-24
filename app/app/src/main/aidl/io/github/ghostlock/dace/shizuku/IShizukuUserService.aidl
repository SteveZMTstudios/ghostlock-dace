// The binder the Shizuku UserService exposes to our app.
//
// The UserService object is constructed INSIDE the Shizuku process, which runs
// as uid 2000 in the SHELL domain.  Every method here therefore executes as
// shell -- measured on this device: Seccomp: 0, Seccomp_filters: 0, so the
// seccomp-lifting write W3 is unnecessary.
//
// AIDL package must match the Java package of the generated Stub.
package io.github.ghostlock.dace.shizuku;

import io.github.ghostlock.dace.shizuku.IShizukuCallback;
import io.github.ghostlock.dace.shizuku.IShizukuStatusCallback;

interface IShizukuUserService {
    // Reserved by Shizuku for destroying the service.
    void destroy() = 16777114;

    /**
     * Run the payload.
     *
     * argv      -- the full command line (payload path first)
     * envBlob   -- "KEY=VALUE\n" lines
     * workDir   -- cwd for the child AND the place the log file lives
     * callback  -- log lines + final exit code
     * statusCb  -- coarse (step, status) markers for the UI
     */
    void runJailbreak(in String[] argv, in String envBlob, in String workDir,
                      IShizukuCallback callback,
                      IShizukuStatusCallback statusCallback) = 2;
}
