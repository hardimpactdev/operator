fn main() {
    // Settings → About shows the commit and date of the build.
    let git = |args: &[&str]| {
        std::process::Command::new("git").args(args).output().ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
    };
    let commit = git(&["rev-parse", "--short", "HEAD"]).unwrap_or_else(|| "unknown".into());
    let dirty = git(&["status", "--porcelain", "--untracked-files=no"]).is_some_and(|s| !s.is_empty());
    println!("cargo:rustc-env=OPERATOR_COMMIT={commit}{}", if dirty { "-dirty" } else { "" });
    let date = std::process::Command::new("date").args(["-u", "+%Y-%m-%d"]).output().ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string()).unwrap_or_default();
    println!("cargo:rustc-env=OPERATOR_BUILD_DATE={date}");
    // A new commit or checkout changes logs/HEAD (in a worktree too).
    if let Some(path) = git(&["rev-parse", "--git-path", "logs/HEAD"]) {
        println!("cargo:rerun-if-changed={path}");
    }
    // Operator's model download server (scripts/publish-models.sh fills it): a build-time setting,
    // MODEL_BASE_URL, else model-base-url.txt. Empty means Hugging Face only. operator-stt gets
    // it as OPERATOR_MODEL_BASE_URL.
    let default = std::fs::read_to_string("model-base-url.txt").unwrap_or_default();
    let default = default.lines().map(str::trim).find(|l| !l.is_empty() && !l.starts_with('#')).unwrap_or("");
    let models = std::env::var("MODEL_BASE_URL").unwrap_or_else(|_| default.to_string());
    let models = models.trim().trim_end_matches('/');
    // Plain http only for a stand-in server on this Mac: the host must end right there
    // (`http://localhost.example.com` is not local).
    let local = ["http://127.0.0.1", "http://localhost"].iter().any(|prefix| {
        models.strip_prefix(prefix).is_some_and(|rest| rest.is_empty() || rest.starts_with([':', '/']))
    });
    if !models.is_empty() && !models.starts_with("https://") && !local {
        panic!("MODEL_BASE_URL must be an https:// address (or http://127.0.0.1 for tests), not {models}");
    }
    println!("cargo:rustc-env=OPERATOR_MODEL_BASE_URL={models}");
    println!("cargo:rerun-if-env-changed=MODEL_BASE_URL");
    println!("cargo:rerun-if-changed=model-base-url.txt");
    println!("cargo:rerun-if-changed=build.rs");
    tauri_build::build()
}
