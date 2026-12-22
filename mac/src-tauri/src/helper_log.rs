//! `helpers.log` in the app data folder: the helpers' stderr lines (diagnostics such as server
//! connection changes, fallbacks, errors and recording ends; never transcripts) and their
//! unexpected exits, each with the time. A dictation that vanished leaves a trace here
//! (2026-10-04: long recordings were lost without one). At 1 MB the log moves to `helpers.log.1`.
use std::{fs::{self, OpenOptions}, io::Write, path::Path, sync::Mutex, time::{SystemTime, UNIX_EPOCH}};

const LIMIT: u64 = 1 << 20;
static WRITE: Mutex<()> = Mutex::new(());

pub fn append(dir: &Path, engine: &str, text: &str) {
    let Ok(_guard) = WRITE.lock() else { return };
    let path = dir.join("helpers.log");
    if fs::metadata(&path).is_ok_and(|m| m.len() > LIMIT) {
        let _ = fs::rename(&path, dir.join("helpers.log.1"));
    }
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&path) {
        let _ = writeln!(file, "{} {engine}: {text}", timestamp(SystemTime::now()));
    }
}

/// UTC, to the millisecond: 2026-10-04T18:30:05.123Z.
fn timestamp(time: SystemTime) -> String {
    let since = time.duration_since(UNIX_EPOCH).unwrap_or_default();
    let (days, rest) = ((since.as_secs() / 86_400) as i64, since.as_secs() % 86_400);
    // Days to a civil date (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z", rest / 3600, rest / 60 % 60, rest % 60, since.subsec_millis())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn timestamps_are_utc() {
        assert_eq!(timestamp(UNIX_EPOCH), "1970-01-01T00:00:00.000Z");
        assert_eq!(timestamp(UNIX_EPOCH + Duration::from_millis(1_791_138_735_250)), "2026-10-04T18:32:15.250Z");
        assert_eq!(timestamp(UNIX_EPOCH + Duration::from_secs(951_782_400)), "2000-02-29T00:00:00.000Z");
    }

    #[test]
    fn appends_and_rotates() {
        let dir = std::env::temp_dir().join(format!("operator-helper-log-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        append(&dir, "speech", "first");
        append(&dir, "native", "second");
        let text = fs::read_to_string(dir.join("helpers.log")).unwrap();
        assert!(text.lines().count() == 2 && text.contains(" speech: first") && text.contains(" native: second"));
        fs::write(dir.join("helpers.log"), vec![b'x'; LIMIT as usize + 1]).unwrap();
        append(&dir, "speech", "after");
        assert!(fs::read_to_string(dir.join("helpers.log")).unwrap().ends_with(" speech: after\n"));
        assert!(dir.join("helpers.log.1").exists());
        fs::remove_dir_all(&dir).unwrap();
    }
}
